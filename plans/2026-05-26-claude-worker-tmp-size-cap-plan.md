# claude-worker /tmp — hard size cap + LRU eviction (replaces time-only cleanup)

## Context

The 2026-05-24 fix (PR #1, merged) put `/tmp` on a **bind mount onto `/workspace/.tmp`** and added `systemd-tmpfiles` 8 h aging via an hourly timer. That works against the *steady-state* form of the leak — but it has three remaining sharp edges:

1. **No hard capacity ceiling.** `/tmp` is a directory on the same 47 GB ext4 device as `/workspace` itself. A genuine burst of forge dry-runs (we observed up to 25 GB/h in the 2026-05-23 incident) can outpace the hourly cleaner and consume the workspace, suffocating Docker, containerd, and the agent's own data. The `8 h` aging is **time-only** — it doesn't react to actual fill pressure.

2. **Migration orphans long-lived processes.** During the live migration, `mv /tmp /tmp.preswap` followed by `rm -rf /tmp.preswap` deleted the running tmux server's socket directory. The tmux server processes survived (open FDs to anonymous inodes), but every reconnect attempt sees "No such file or directory" and starts a fresh server — what the user observed as "claude-workers reset overnight." The plan flagged the risk; the procedure didn't enforce a drain.

3. **`/workspace` and `/tmp` share fate.** They're the same filesystem. A bug or misconfiguration that fills `/tmp` also fills the path Docker and containerd write to (which IS k3s state on the rdxa hypervisor hosts, and Docker's state inside the claude-worker VMs). Sharing fate is bad isolation.

The user's proposal — "mount `/tmp` on a separate partition, watch it, evict oldest when > 60 %, like log rotation" — directly addresses all three. The system layer enforces a hard cap (writes ENOSPC when full); a size-driven watcher reacts to real pressure (not wall-clock time); and a separate filesystem isolates `/tmp` from the workspace's other tenants.

A sparse image wouldn't give true capacity isolation (writes to `/tmp` allocate backing blocks from `/workspace`, so a burst can still squeeze Docker's space). **We preallocate the image with `fallocate -l 12G`** so the 12 GB is permanently reserved on `/workspace` at install time. Backing-filesystem ENOSPC stays impossible from the `/tmp` workload after install.

### Constraints driving the design choice

- **No Incus instance reconfiguration.** The VMs have a 31 GB root disk and a 47 GB data disk (already mounted on `/workspace`). Adding a third disk would require Incus VM reconfig + reboot per VM. Out of scope; we work within the existing layout.
- **No tmpfs.** RAM is 6 GiB per VM, of which ~2-3 GiB is already in use by claude-agent + Docker + ttyd + tmux + the bootstrap respawn loops. A tmpfs of any useful size would compete with that workload.
- **Per-VM consistency.** All four claude-worker VMs must end up identically configured. Bootstrap template is the source of truth.
- **Bootstrap ordering bug to fix.** The current `/tmp` hygiene block (lines 96-200 of `claude-worker-bootstrap.sh.tftpl`) runs BEFORE the `/workspace` mount logic at line 262. On a fresh VM this would hard-fail at the new `mountpoint -q /workspace` precondition. The existing VMs got away with it because the block was applied via SSH push, not first-boot. **This plan moves the /tmp block to after the /workspace mount logic** (right after Section 1's mount completes, before Section 2 Docker setup at line 401).

### Why a loopback file (not a partition split)

We get the **isolation properties of a separate filesystem** by carving a preallocated loopback image out of `/workspace`:

```
/workspace/.tmp/         ← directory, root:root, 0700 (hijack-resistant)
   └── img               ← preallocated 12 GiB ext4 image, root:root, 0600
        ↓ mount loop
       /tmp              ← capped, isolated, evictable
```

- No disk repartitioning (which would force VM downtime and is error-prone on Incus VMs).
- Hard cap on `/tmp` size (12 GiB; rest of `/workspace` is shielded).
- Reserved on disk at install (`fallocate`), not sparse — `/workspace` cannot back-pressure `/tmp` after install.
- The PARENT DIRECTORY of the image is `0700 root:root`. The image file is `0600 root:root`. `/workspace` itself is `claude-agent:c4 g+rws+x` (group-writable by `c4`), but neither claude-agent nor c4 can traverse into `/workspace/.tmp/` or replace the image inode. The image kernel-mount path is not user-controlled.
- Surfaces as a separate device in `df`, `findmnt`, Prometheus node-exporter — easy to monitor.

### Why 12 GB (and how to revisit)

Capacity math from the 2026-05-23 incident: forge dry-runs produced ~52 GB/day in bursts, ~2 GB/h average. 12 GB covers ~6 h of average production before hitting the cap. Once the cap is reached:

- The bursting tool sees `ENOSPC` on the next write — a clean failure, surfaced in logs, with no host-level impact. **`ENOSPC` is the designed safety valve**, not something the watcher always prevents — at 25 GB/h burst, a 5-min watcher interval is ~2 GB of growth, and a single large write can ENOSPC between ticks.
- The watcher (Approach §2) drops `/tmp` usage back to ~50 % within minutes of the high-water threshold.

If `/tmp` regularly approaches the cap in steady state, that's the signal to raise it (or to fix the upstream tool). 12 GB is the *defensive* default; 4 GB or 25 GB are valid variations on the same design.

## Approach

Three layers, in order of how aggressively they react.

### 1. Hard-capped loopback `/tmp`

Bootstrap creates `/workspace/.tmp/img` (preallocated, 12 GiB, ext4) and mounts it at `/tmp` via fstab:

```
# /etc/fstab (managed by bootstrap)
/workspace/.tmp/img  /tmp  ext4  loop,nodev,nosuid,nofail,x-systemd.requires=/workspace  0  0
```

- `loop` — kernel loopback driver (built in to Debian 12).
- `nodev,nosuid` — defense in depth on a world-writable persistent scratch mount.
- `nofail` — missing image doesn't drop boot into emergency mode.
- `x-systemd.requires=/workspace` — `/workspace` must be mounted first; systemd's fstab generator turns this into an `After=`/`Requires=` edge.
- `passno=0` — **skip boot-time fsck**. Manual fsck-after-mount would be unsafe (ext4 is online), and boot ordering between the loop file and the systemd-fsck unit on a file-backed mount is fragile on Debian 12. The fs is ephemeral anyway — corruption recovery is "delete the image and let bootstrap recreate it".

**Idempotent image creation** — the bootstrap goes through ALL of the following checks; any failure causes recreation (only when `/tmp` is NOT currently mounted from the image):

1. File exists at `/workspace/.tmp/img`.
2. Apparent size is exactly the expected `IMG_SIZE` (12 GiB).
3. Allocated blocks ≈ size (i.e. preallocated, not sparse). Verify via `du -B1`.
4. `blkid TYPE=ext4` reports ext4.
5. Owner `root:root`, mode `0600`.
6. Parent `/workspace/.tmp/` is `root:root 0700`.

If any check fails AND the image is not currently mounted, the bootstrap re-creates: remove → `install -d -m 0700 -o root -g root /workspace/.tmp` → `fallocate -l 12G /workspace/.tmp/img` → `chmod 0600 /workspace/.tmp/img` → `mkfs.ext4 -m 0 -F -L workspace-tmp /workspace/.tmp/img` → done. **`-m 0` sets zero reserved blocks** so the full 12 GiB is usable by non-root (sudo-only tests would otherwise hide non-root ENOSPC).

If the image IS currently mounted but fails a check (e.g. wrong owner), the bootstrap logs the discrepancy and continues — it will not recreate a live image (that would destroy `/tmp`).

**Post-mount health check**: after mounting `/tmp`, the bootstrap asserts `losetup -no BACK-FILE "$(findmnt -no SOURCE /tmp)"` equals `/workspace/.tmp/img`. Mismatch → fail loudly. This protects against the `nofail` degraded-mode case where `/tmp` silently stays on the root fs.

The bind-mount-on-`/workspace/.tmp` from the 2026-05-24 PR is **removed and superseded**.

### 2. Size-driven eviction watcher

A shell script lives at `/usr/local/sbin/tmp-evict`. A systemd timer fires it every 5 minutes:

```
# /etc/systemd/system/tmp-evict.timer
[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
AccuracySec=30s

# /etc/systemd/system/tmp-evict.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/tmp-evict
```

**Service-side safety rails** (codified in the script's preamble):

- **`flock -n /run/tmp-evict.lock`** at entry. The script is also runnable manually; the lock prevents races with concurrent invocations or with `systemd-tmpfiles-clean.service` if it overlaps an eviction.
- **Mount assertion**: `findmnt -no SOURCE /tmp` must equal `/dev/loopN` and `losetup -no BACK-FILE` of that loopN must equal `/workspace/.tmp/img`. **If `/tmp` is on the root fs (degraded mode), the script bails with an error and a journal entry — DOES NOT proceed to delete anything.**
- **Effective tmpfiles excludes parsed via `systemd-tmpfiles --cat-config`**, not via naive whitespace splitting of conf files. This picks up the upstream `tmp.conf` excludes (`.X11-unix`, `systemd-private-%b-*`, etc.) AND our `00-tmp-retention.conf` + `zz-tmp-keep.conf` rules, AND respects tmpfiles globs/comments.

**Algorithm:**

1. Read `df --output=pcent /tmp` → current usage percentage.
2. If `< 60` → exit 0.
3. List immediate children of `/tmp` (depth-1), excluding:
   - Anything matched by an `x` rule in the effective tmpfiles config (from step above).
   - Hard-coded sanity list: `tmux-*`, `ssh-*`, `.X11-unix`, `.ICE-unix`, `.font-unix`, `.Test-unix`, `.XIM-unix`, `systemd-private-*`, `dbus-*`, `pulse-*`, `gpg-*`.
4. For each remaining candidate, compute **activity score** = max of:
   - Top-level dir mtime.
   - **Recursive newest mtime** of any file inside (`find <dir> -type f -printf '%T@\n' | sort -n | tail -1`). Catches "old parent, fresh nested file" — the in-flight false-positive case parent-only-mtime missed in 2026-05-23.
   - **Open-file activity**: if `fuser -m <dir>` returns any PID, treat as "active now" (highest score). `fuser` is in `psmisc` which is already installed.
5. Sort candidates by activity score ascending (least-recent-activity first).
6. Delete in that order. After each delete, re-read `df`. Stop when `< 50` (low water).
7. **Open-deleted handling**: if `df` does not decrease after a delete (file was open; inode lingers until the writer exits), log the candidate with its open-PID list and skip without counting it against the eviction quota — moving to the next candidate. Bounded retry to avoid infinite loops.
8. **Quota guard**: if we have evicted every non-excluded candidate AND `df` is still ≥ 50, exit non-zero with a clear error. Operator-visible signal that the cap is too small OR exclusions cover too much OR open-deleted dominates.

Hysteresis: 60 % high, 50 % low — 10 percentage points of buffer (~1.2 GiB on a 12 GiB cap). Enough to absorb a few minutes of further burst without immediate re-trigger.

Log every action via `echo "$(date -Iseconds) ${action} ${path} (...)"` — captured by journald via the service unit. Operator can audit via `journalctl -u tmp-evict.service`.

### 3. Time-based cleanup retained as a slow backstop

The existing `/etc/tmpfiles.d/00-tmp-retention.conf` with `d /tmp 8h` and its `x` exclusions stays in place. It handles the *boring* case: small files no tool cleans up but no one's touching either. The size watcher handles the *interesting* case: bursts of large dirs. Together they cover both shapes of leak with overlapping defense.

### Bootstrap-template-level changes outside the hygiene block

Two changes elsewhere in the template + one terraform change:

- **Move the hygiene block** from line ~96 (currently before `/workspace` mount logic) to right after Section 1's `/workspace` mount logic completes (around line 395, before Section 2 Docker setup). This fixes the ordering bug — `mountpoint -q /workspace` precondition now passes on fresh boot.
- **Restic exclude**: the bootstrap installs `restic-backup.service` which runs `restic backup ... /workspace ...` daily (line 985). Add `--exclude /workspace/.tmp` to that ExecStart so the 12 GiB image isn't scanned/backed up every night.
- **Terraform: change the bootstrap upload destination**. `platform/incus.tf:210` currently uploads `claude-worker-bootstrap.sh` to `/tmp/...`. A full capped `/tmp` would block bootstrap re-runs (chicken-and-egg). Change destination to `/root/claude-worker-bootstrap.sh`. Kubeconfig fan-out at `incus.tf:271,276` is small (a few KB), tolerates a tight `/tmp` — leave those at `/tmp` to minimize blast radius of this change.

### Migration procedure (avoids yesterday's tmux orphan)

A single migration script handles the live cutover per VM:

1. **Pre-flight assertions**:
   - `df /workspace` has at least 13 GiB available (12 for image + 1 GiB margin).
   - `mountpoint -q /workspace` succeeds.
   - Document what's in `/tmp` for the operator: `du -sh /tmp/*`.
2. **Stop services that hold `/tmp` open**:
   - `systemctl stop ttyd.service` (named systemd service — clean stop). After stop, no `tmux new-session -A -s main` clients are running.
   - `systemctl stop restic-backup.service` if active (defensive; the daily timer might be mid-run).
   - **Hard stop on failure**: if any service refuses to stop in 10s, abort the migration and surface for operator handling.
3. **Quiesce the tmux server** (separately, since it's not a systemd service in this setup):
   - `tmux kill-server 2>/dev/null || true` — cleanly closes the orphan-prone server. Bootstrap respawn loops (children of `tmux new-session`) exit when their parent dies.
   - `fuser -mk /tmp 2>&1` lists remaining holders. Anything still open after this is the operator's call (rare).
4. **Unmount the existing bind**: `umount /tmp`. **Hard stop on failure** — busy `/tmp` masks the tmux-orphan class we're trying to avoid.
5. **Audit and remove old `/workspace/.tmp` (was the bind target)**:
   - `du -sh /workspace/.tmp` — record content size in journal.
   - If non-empty: operator notice in log, then `rm -rf /workspace/.tmp` (was ephemeral content; same retention contract as `/tmp` itself).
6. **Stage the loopback**:
   - `install -d -m 0700 -o root -g root /workspace/.tmp`
   - `fallocate -l 12G /workspace/.tmp/img`
   - `chmod 0600 /workspace/.tmp/img`
   - `mkfs.ext4 -m 0 -F -L workspace-tmp /workspace/.tmp/img` (~5 s)
7. **Update fstab atomically**: `grep -v` filter to remove ANY pre-existing `/tmp` lines (old bind, stale image attempts), then append the new line. Use `cmp -s + install` to a temp file for the rewrite.
8. **`systemctl daemon-reload`** so the fstab generator picks up the new entry.
9. **`mount /tmp`** + **health-check assertion**: `losetup -no BACK-FILE "$(findmnt -no SOURCE /tmp)"` equals `/workspace/.tmp/img`.
10. **Install watcher + timer**: `tmp-evict` script + `.timer`/`.service` units; `systemctl daemon-reload && systemctl enable --now tmp-evict.timer`.
11. **Restart ttyd**: `systemctl start ttyd.service`. Its child `tmux new-session -A -s main` starts a fresh tmux server in the NEW `/tmp/tmux-1000/` (on the loop image). Bootstrap-style windows reform via the existing setup.
12. **Sanity**: `df /tmp`, `findmnt /tmp`, `losetup -j /workspace/.tmp/img`, `systemctl list-timers tmp-evict.timer`.

The drain step (2-3) is what prevents the tmux orphan class. Migration completes in ~10-20 s per VM.

## Critical files

- `platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl` — three edits:
  1. **Move** the existing `/tmp` hygiene block (currently lines 96-200) to right after Section 1's `/workspace` mount logic completes (after line ~395).
  2. **Replace** the block with: (a) drain → unmount → loopback create → fstab line → mount → health check, (b) tmp-evict script + units install, (c) tmpfiles retention conf + zz-tmp-keep + hourly drop-in (retained from prior PR).
  3. **Add** `--exclude /workspace/.tmp` to the `restic backup` ExecStart in Section 11.
- `platform/incus.tf` — change `null_resource.claude_worker_incus_bootstrap.provisioner.file.destination` from `/tmp/claude-worker-bootstrap.sh` to `/root/claude-worker-bootstrap.sh`, and update the corresponding `remote-exec` `chmod +x` + `sudo` invocation lines.
- `<runtime only>` per-VM:
  - `/workspace/.tmp/` (dir, `0700 root:root`).
  - `/workspace/.tmp/img` (12 GiB preallocated ext4, `0600 root:root`).
  - `/etc/fstab` line replaced.
  - `/usr/local/sbin/tmp-evict` (`0755 root:root`).
  - `/etc/systemd/system/tmp-evict.{service,timer}` (`0644 root:root`).
  - Old `/workspace/.tmp` directory contents removed.

## Verification

1. **Loopback mount & backing-file verification on each VM**:
   - `findmnt /tmp` shows fstype `ext4`, source `/dev/loopN`, options include `loop,nodev,nosuid`.
   - `losetup -no BACK-FILE "$(findmnt -no SOURCE /tmp)"` equals `/workspace/.tmp/img`.
   - `df -h /tmp` shows ~12 GiB total.
   - `stat -c '%a %U %G' /workspace/.tmp` → `700 root root`.
   - `stat -c '%a %U %G' /workspace/.tmp/img` → `600 root root`.
   - `du -B1 /workspace/.tmp/img` ≈ 12 GiB (preallocated, not sparse).
   - `blkid /workspace/.tmp/img` shows `TYPE="ext4"` and `LABEL="workspace-tmp"`.

2. **Hard cap test** (controlled, on `claude-worker-1`):
   - `df /workspace` baseline recorded.
   - As `c4` (NOT sudo, to test non-root ENOSPC): `dd if=/dev/zero of=/tmp/non-root-fill bs=1M count=11500 status=progress` — succeeds.
   - As `c4`: `dd if=/dev/zero of=/tmp/non-root-overflow bs=1M count=1500 status=progress` — **fails with `No space left on device`**.
   - `df /workspace` afterwards: unchanged from baseline (loop image is preallocated → no new blocks consumed on `/workspace`).
   - `dmesg --since '5 min ago' | grep -iE 'loop|ext4'` shows NO I/O errors.
   - `rm /tmp/non-root-fill /tmp/non-root-overflow` — cleanup.

3. **Eviction watcher boundary tests** (on `claude-worker-1`):
   - Plant sentinels totalling ~9 GiB (above 60 % of 12 GiB):
     ```sh
     for i in $(seq 1 12); do
       mkdir /tmp/evict-test-$i
       dd if=/dev/zero of=/tmp/evict-test-$i/blob bs=1M count=750 status=none
       touch -d "$i hours ago" /tmp/evict-test-$i  # mtimes spread across 12 h
     done
     ```
   - Run `sudo /usr/local/sbin/tmp-evict`.
   - **Expect**: oldest dirs deleted first; final `df /tmp` < 50 %; `journalctl -u tmp-evict.service -n 50` shows the deletion log; clean exit (code 0).
   - **Active-writer negative test**: re-plant test dirs, but inside one OLD dir, leave a background process writing: `( cd /tmp/evict-test-12 && bash -c 'while true; do echo x >> active-write; sleep 1; done' ) &`. Run `tmp-evict`. Expect: that specific dir is PRESERVED (recursive newest-mtime check OR `fuser -m` detects the open writer). Cleanup: kill the background process, rerun, expect the dir to be deleted in the next sweep if old enough.
   - **IPC exclusion test**: plant `/tmp/tmux-sentinel` with `touch -d '48 hours ago' /tmp/tmux-sentinel`. Run `tmp-evict`. Expect: preserved (matches `tmux-*` exclude).
   - **Operator exclusion test**: plant `/tmp/sentinel-keep` 24h old + add `x /tmp/sentinel-keep` to `zz-tmp-keep.conf`. Run `tmp-evict`. Expect: preserved.
   - **Mount-assertion test**: temporarily simulate degraded mode by `mount --move /tmp /mnt/old-tmp` (or similar — careful), then `tmp-evict` should ABORT with mount-assertion failure, leaving root-fs `/tmp` untouched.

4. **Timer cadence**: `systemctl list-timers tmp-evict.timer` shows NEXT trigger within 5 min. After it fires under idle conditions, `journalctl -u tmp-evict.service -n 5` shows clean exit (`/tmp` < 60 %, no-op).

5. **No-tmux-orphan migration**: post-migration on each VM, `tmux ls` (as `c4` via SSH) returns the bootstrap-style sessions list, not "error connecting". `ttyd.service` is active. Browsing to the ttyd URL attaches to a working session.

6. **Time-based backstop retained**: `sudo systemd-tmpfiles --cat-config | grep -B1 '^d /tmp '` shows our `d /tmp 1777 root root 8h` rule (from `/etc/tmpfiles.d/00-tmp-retention.conf`) is the effective one (Debian's upstream `q /tmp ... -` shows as duplicate, ignored).

7. **Cross-VM identity**:
   - sha256 of `/usr/local/sbin/tmp-evict`, `tmp-evict.service`, `tmp-evict.timer` match across all 4 VMs.
   - All 4 fstab `/tmp` lines reference `/workspace/.tmp/img` (no stale bind lines).
   - `tmp-evict.timer` is `enabled` + `active` on each.
   - Image owner/mode/size/blkid match canonical on all 4.
   - Parent dir `/workspace/.tmp/` is `0700 root:root` on all 4.
   - `losetup -no BACK-FILE` for `/tmp`'s source equals `/workspace/.tmp/img` on all 4.

8. **Restic exclude effective**: on one VM, `systemctl cat restic-backup.service | grep -- '--exclude'` includes `/workspace/.tmp`. A test run (`systemctl start restic-backup.service`) does not balloon the snapshot size.

9. **24-hour soak**: T+24 h, all 4 VMs `df -h /tmp` shows steady-state usage well under 60 %. `journalctl -u tmp-evict.service --since '24h ago'` shows the timer fired ~288 times (every 5 min) with mostly clean exits; any evictions logged.

10. **Idempotency (incl. partial-failure states)**: re-running the bootstrap template against a fixed VM yields no observable change in the new files' content/mode/owner/size. Specific partial-failure paths to test:
    - Old bind line still in fstab → bootstrap removes it.
    - Image exists but wrong size or wrong owner → bootstrap re-creates only if NOT mounted; otherwise logs discrepancy.
    - Image exists and is currently attached to a loop device but NOT mounted at `/tmp` (somehow) → bootstrap detaches via `losetup -d` and reuses or recreates.
    - tmp-evict half-installed (script present, timer missing) → bootstrap completes the install.
    - `/workspace/.tmp` still a directory (not the image) → bootstrap empties it, treats as fresh.

## Out of scope

- **Switching to tmpfs `/tmp`**: would tie `/tmp` to RAM; 6 GiB minus k8s/agents leaves too little. Loopback gives us the isolation + cap without the RAM tax. Tmpfs documented as an alternative but not pursued.
- **Prometheus alert on `/tmp` fill**: meaningful now that `/tmp` is its own device in node-exporter's view. But the claude-worker VMs aren't yet scraped by the kube-prometheus-stack node-exporter DaemonSet (the rdxa k3s hosts ARE; the Incus VMs inside them are NOT). That coverage gap is a separate workstream — same one called out at the end of the 2026-05-24 plan.
- **Per-tool `$TMPDIR` redirection (e.g. forge → `/workspace/forge-tmp`)**: would shift the load off `/tmp` entirely for known-leaky tools. Requires application/agent cooperation; doesn't replace `/tmp` discipline.
- **Resizing the loopback image**: separate procedures (NOT lumped together — `e2fsck` is offline-only):
  - **Online GROW** (e.g. 12 GiB → 25 GiB): with `/tmp` still mounted, `fallocate -l NEW_SIZE /workspace/.tmp/img` (extends backing file), then `resize2fs /dev/loopN` (online ext4 grow). No fsck.
  - **OFFLINE SHRINK** (12 GiB → 4 GiB): drain + `umount /tmp` first. Then `e2fsck -f /workspace/.tmp/img`, `resize2fs /workspace/.tmp/img NEW_SIZE`, `truncate -s NEW_SIZE /workspace/.tmp/img`, remount. Ext4 doesn't shrink while mounted.
- **Eliminating the time-based backstop** (`systemd-tmpfiles-clean.timer` + `d /tmp 8h`): redundant once the size watcher proves stable. Keep both for now; collapse later once we have data showing the watcher catches everything.

<!-- codex-review-status: finalized -->
