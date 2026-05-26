# claude-worker /tmp — hard size cap + LRU eviction (replaces time-only cleanup)

## Codex Review

- The design is directionally sound, but a sparse loopback image is not full capacity isolation: `/tmp` is capped logically, while `/workspace` backing-space exhaustion can still cause loop/ext4 I/O failures.
- The highest security risk is placing a root-mounted ext4 image directly under the currently writable `/workspace`; an unprivileged worker can potentially replace what root later mounts.
- The eviction watcher needs safety rails before implementation: mount-source assertion, `flock`, active-open-file protection, and robust parsing/testing of tmpfiles exclusions.
- Boot and migration assumptions need tightening around current bootstrap ordering, `nofail`, fsck ordering, and `e2fsck` being offline-only.
- Verification should add backing-filesystem checks, non-root fill tests, reboot/failure-mode tests, restic/snapshot impact, and active-writer eviction tests.

## Context

The 2026-05-24 fix (PR #1, merged) put `/tmp` on a **bind mount onto `/workspace/.tmp`** and added `systemd-tmpfiles` 8 h aging via an hourly timer. That works against the *steady-state* form of the leak — but it has three remaining sharp edges:

1. **No hard capacity ceiling.** `/tmp` is a directory on the same 47 GB ext4 device as `/workspace` itself. A genuine burst of forge dry-runs (we observed up to 25 GB/h in the 2026-05-23 incident) can outpace the hourly cleaner and consume the workspace, suffocating Docker, containerd, and the agent's own data. The `8 h` aging is **time-only** — it doesn't react to actual fill pressure.

2. **Migration orphans long-lived processes.** During the live migration, `mv /tmp /tmp.preswap` followed by `rm -rf /tmp.preswap` deleted the running tmux server's socket directory. The tmux server processes survived (open FDs to anonymous inodes), but every reconnect attempt sees "No such file or directory" and starts a fresh server — what the user observed as "claude-workers reset overnight." The plan flagged the risk; the procedure didn't enforce a drain.

3. **`/workspace` and `/tmp` share fate.** They're the same filesystem. A bug or misconfiguration that fills `/tmp` also fills the path Docker and containerd write to, which can break k3s/pods on the host hypervisor (claude-worker VMs run claude-agent + Docker, not k3s, but the principle stands — sharing fate is bad isolation).

The user's proposal — "mount `/tmp` on a separate partition, watch it, evict oldest when > 60 %, like log rotation" — directly addresses all three. The system layer enforces a hard cap (writes ENOSPC when full); a size-driven watcher reacts to real pressure (not wall-clock time); and a separate filesystem isolates `/tmp` from the workspace's other tenants.
<!-- codex: correctness (high): Sparse loopback gives a logical /tmp cap, but it does not fully isolate /workspace capacity; backing-filesystem ENOSPC can still surface as loop I/O errors and may corrupt or remount the /tmp ext4 filesystem. -->

### Constraints driving the design choice

- **No Incus instance reconfiguration.** The VMs have a 31 GB root disk and a 47 GB data disk (already mounted on `/workspace`). Adding a third disk would require Incus VM reconfig + reboot per VM. Out of scope; we work within the existing layout.
- **No tmpfs.** RAM is 6 GiB per VM, of which ~2-3 GiB is already in use by claude-agent + Docker + ttyd + tmux + the bootstrap respawn loops. A tmpfs of any useful size would compete with that workload.
- **Per-VM consistency.** All four claude-worker VMs must end up identically configured. Bootstrap template is the source of truth.
<!-- codex: integration (high): In the current template, the /tmp hygiene block appears before the code that formats and mounts /workspace; replacing it in place will fail on fresh/rebuilt VMs unless the /workspace setup is moved earlier or split into a prelude. -->

### Why a loopback file (not a partition split)

We get the **isolation properties of a separate filesystem** by carving a sparse loopback image out of `/workspace`:

```
/workspace/.tmp.img         ← sparse 12 GB ext4 image
   ↓ mount loop
/tmp                        ← capped, isolated, evictable
```
<!-- codex: security (high): /workspace is currently chowned/chmodded as writable by claude-agent/c4 in the bootstrap, so /workspace/.tmp.img can be renamed or replaced unless the parent path is protected; root would later mount a user-controlled ext4 image, which is kernel attack surface. -->

- No disk repartitioning (which would force VM downtime and is error-prone on Incus VMs).
- Hard cap on `/tmp` size (12 GB; rest of `/workspace` is shielded).
<!-- codex: correctness (high): This shielding is only partial with a sparse image: /tmp can still consume up to 12 GB of /workspace as blocks are allocated, and Docker/containerd can consume backing space that /tmp later needs. Preallocate with fallocate if the 12 GB must be reserved. -->
- Resize in place via `truncate -s NEW_SIZE` + `e2fsck` + `resize2fs` (online if the kernel supports it; offline otherwise — a few seconds).
<!-- codex: correctness (medium): The resize recipe mixes online and offline operations. e2fsck must not run on a mounted image; online ext4 grow is truncate/fallocate plus resize2fs only, while shrink requires unmount, fsck, resize2fs, then truncation. -->
- Surfaces as a separate device in `df`, `findmnt`, Prometheus node-exporter — easy to monitor.

### Why 12 GB (and how to revisit)

Capacity math from the 2026-05-23 incident: forge dry-runs produced ~52 GB/day in bursts, ~2 GB/h average. 12 GB covers ~6 h of average production before hitting the cap. Once the cap is reached:

- The bursting tool sees `ENOSPC` on the next write — a clean failure, surfaced in logs, with no host-level impact.
- The watcher (see Approach §2) drops `/tmp` usage back to ~50 % within 5 minutes.
<!-- codex: edge-case (medium): At the stated 25 GB/h burst rate, a 5-minute interval is roughly 2.1 GB of growth, and a single large write can still hit ENOSPC before eviction. Treat ENOSPC as the designed safety valve, not something the watcher always prevents. -->

If `/tmp` regularly approaches the cap in steady state, that's the signal to raise it (or to fix the upstream tool). 12 GB is the *defensive* default; 4 GB or 25 GB are valid variations on the same design.

## Approach

Three layers, in order of how aggressively they react:

### 1. Hard-capped loopback `/tmp`

Bootstrap creates `/workspace/.tmp.img` (sparse, 12 GB, ext4) and mounts it at `/tmp` via fstab:

```
# /etc/fstab (managed by bootstrap)
/workspace/.tmp.img  /tmp  ext4  loop,nodev,nosuid,nofail,x-systemd.requires=/workspace  0  2
```

- `loop` — kernel loopback driver (built in to Debian 12).
- `nodev,nosuid` — same hardening as the bind-mount version.
- `nofail,x-systemd.requires=/workspace` — `/workspace` must be mounted first; missing image doesn't drop boot into emergency mode.
<!-- codex: integration (medium): nofail avoids emergency mode but can silently degrade to root-backed /tmp if the image or /workspace is unavailable; add a boot-time health check that fails loudly when findmnt/losetup do not match the intended backing image. -->
- The `2` in the fsck field — checked after the root fs on boot, fast.
<!-- codex: correctness (medium): passno=2 for a regular file-backed loop image depends on systemd-fsck ordering after /workspace is mounted; verify the generated units on Debian 12. Manual mount during migration will not perform this fsck. -->

Image is created once (idempotent: only `mkfs.ext4` if blank). The bind-mount-on-`/workspace/.tmp` from the previous plan is **removed and superseded**.
<!-- codex: edge-case (high): Idempotency must validate more than file existence/size: confirm the image is not mounted before mkfs, TYPE=ext4, expected label/UUID, root-only ownership/mode, and clean fs state. A partial rerun with mkfs.ext4 -F against the live image would destroy /tmp. -->

### 2. Size-driven eviction watcher (the "log rotation" idea)

A small shell script lives at `/usr/local/sbin/tmp-evict`. A systemd timer fires it every 5 minutes:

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
<!-- codex: integration (medium): The service should assert that /tmp is the intended loop mount before deleting anything; otherwise a degraded boot can make tmp-evict clean the root filesystem's /tmp. -->

The script:

1. Reads `df --output=pcent /tmp` to get current usage percentage.
2. If `< 60`, exits 0 (no work).
3. If `>= 60`, lists immediate children of `/tmp` (depth-1), excluding IPC/runtime paths (same `x` patterns as before: `.X11-unix`, `tmux-*`, `ssh-*`, `systemd-private-*`, etc., plus any user-listed paths from `/etc/tmpfiles.d/zz-tmp-keep.conf`).
<!-- codex: security (medium): IPC exclusion completeness and tmpfiles parsing are underspecified. Include common dbus/pulse/gpg-agent/Wayland/.X*-unix/tmux/ssh/systemd-private cases as explicit tests, and preserve tmpfiles glob/comment semantics instead of naive whitespace splitting. -->
4. Sorts the remaining entries by **mtime ascending** (oldest first).
<!-- codex: correctness (high): Top-level directory mtime is not reliable LRU for active work; modifying files inside an existing directory does not update the parent directory mtime, so the watcher can delete active long-running scratch dirs. Check open files and/or recursive newest mtime before deletion. -->
5. Deletes entries in that order until usage drops below **50 %** (5-point hysteresis — avoids thrashing if eviction lands us back at 59 %).
<!-- codex: edge-case (medium): Add flock around tmp-evict. systemd will not normally start the same active oneshot twice, but manual runs and the hourly tmpfiles cleaner can overlap and race deletion/logging. -->
<!-- codex: correctness (low): 60% high and 50% low is 10 percentage points of hysteresis, not 5. -->
6. Logs each deletion to stdout (captured by journald, visible via `journalctl -u tmp-evict.service`).
7. If we delete every non-excluded entry and `/tmp` is *still* above 50 %, logs an error and exits non-zero — this is the operator-visible signal that the cap is too small for the workload OR the IPC exclusion list is too aggressive.

Hysteresis specifics:
- High-water mark: **60 %** — triggers eviction.
- Low-water mark: **50 %** — stop evicting once we cross it on the way down.
- Together: each eviction run frees at least 10 % of `/tmp` capacity (~1.2 GB at the 12 GB default), enough to absorb a few minutes of further burst.
<!-- codex: edge-case (medium): If the deleted file is still open, df usage will not drop until the writer exits; the script should report open-deleted space separately instead of continuing to delete unrelated entries. -->

### 3. Time-based cleanup retained as a slow backstop

The existing `/etc/tmpfiles.d/00-tmp-retention.conf` with `d /tmp 8h` and its `x` exclusions stays in place. It handles the *boring* case: small files no tool cleans up but no one's touching either. The size watcher handles the *interesting* case: bursts of large dirs. Together they cover both shapes of leak with overlapping defense.

### Migration procedure (avoids yesterday's tmux orphan)

Per VM:

1. **Quiesce processes that hold `/tmp` open** (the missing step from yesterday):
   - `pkill -TERM -f 'while true; do.*sleep 0\.5'` — the bootstrap respawn loops.
   - `pkill -TERM -f '^tmux: server'` — the tmux servers themselves.
   - `pkill -TERM -f '^ttyd '` — the in-browser shell server (its child `tmux new-session -A` will fail; it'll respawn cleanly on next browser connect).
   - Wait 5 s for processes to exit (they're SIGTERM-friendly).
   - `lsof /tmp 2>/dev/null | tail -n +2` — if anything is still open, fall back to `pkill -KILL -f '<that match>'` (operator decides per-VM).
<!-- codex: integration (medium): These pkill patterns are broad and process-string based; prefer stopping ttyd.service plus known dashboard/session launchers, then verify with lsof/fuser. Also lsof is not installed by the current base package list. -->
2. **Unmount the existing bind**: `umount /tmp`.
<!-- codex: edge-case (medium): Treat umount failure as a hard stop. Continuing after a busy /tmp leaves ambiguous state and can mask the exact tmux-orphan class this migration is trying to avoid. -->
3. **Stage the loopback**: `truncate -s 12G /workspace/.tmp.img` (sparse — instant), `mkfs.ext4 -F /workspace/.tmp.img` (~5 s).
<!-- codex: correctness (medium): mkfs.ext4 defaults to 5% reserved blocks; for /tmp that wastes about 600 MB and makes non-root workloads hit ENOSPC earlier than sudo-based tests. Use mkfs.ext4 -m 0 or tune2fs -m 0 if the full cap should be usable. -->
4. **Update fstab**: replace the old `/workspace/.tmp  /tmp  none  bind,...` line with the new `/workspace/.tmp.img  /tmp  ext4  loop,...` line. Reuse `cmp -s + install` pattern.
<!-- codex: edge-case (low): The replacement should remove both old bind lines and any stale prior image lines before appending; grep-only addition can leave duplicate /tmp fstab entries after a failed attempt or option change. -->
5. **`systemctl daemon-reload` + `mount /tmp`** — verifies mount + Wants ordering.
6. **Install watcher + timer**: `tmp-evict` script + `.timer`/`.service` units, `systemctl daemon-reload && systemctl enable --now tmp-evict.timer`.
7. **Re-run the bootstrap section** that sets up tmux + ttyd (or just `systemctl restart` the ttyd service if there is one) so the dashboards come back.
8. **Sanity**: `df /tmp` shows 12 GB, `findmnt /tmp` shows `/workspace/.tmp.img`, `systemctl list-timers tmp-evict.timer` shows next trigger.

This procedure is **scripted** and runs end-to-end. Migration completes in <15 s per VM. The drain step (1) is what prevents tmux orphaning — same root cause as yesterday's reset, fixed by enforcing it.

### Old `/workspace/.tmp` directory

After migration, the old bind target `/workspace/.tmp` (a directory on `/workspace`) is no longer referenced. The bootstrap removes it (`rmdir /workspace/.tmp 2>/dev/null || true`) so it doesn't accumulate stale state.
<!-- codex: edge-case (medium): rmdir silently leaves non-empty stale data behind; the migration needs an explicit du/audit/removal step for old /workspace/.tmp contents, or the previous leak residue remains charged to /workspace. -->

## Critical files

- `platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl` — REPLACE the bind-mount block (added in commit `551f8d4`, hardened in `74736e3`) with:
  1. Drain step (quiesce processes if `/tmp` is already a bind — first-time only).
  2. Loopback image creation (idempotent — skip if image exists with right size).
  3. fstab line for `/workspace/.tmp.img → /tmp` (replaces bind line).
  4. `mkdir /workspace/.tmp.img.lostandfound` rmdir of the now-unused `/workspace/.tmp`.
<!-- codex: correctness (low): /workspace/.tmp.img is a file, so mkdir /workspace/.tmp.img.lostandfound is nonsensical as written; clarify or remove this step. -->
  5. Install `/usr/local/sbin/tmp-evict` + `tmp-evict.{service,timer}` units.
  6. `daemon-reload` + `enable --now tmp-evict.timer`.
  Existing 4-layer code from the prior PR (`00-tmp-retention.conf`, `zz-tmp-keep.conf`, `systemd-tmpfiles-clean.timer` hourly drop-in) stays.
- `<runtime only>` per-VM:
  - `/workspace/.tmp.img` (12 GB sparse ext4 image).
  - `/etc/fstab` line replaced.
  - `/usr/local/sbin/tmp-evict` (executable shell script).
  - `/etc/systemd/system/tmp-evict.service` + `tmp-evict.timer`.
  - Old `/workspace/.tmp` directory removed.
<!-- codex: integration (medium): Existing Terraform provisioners upload the bootstrap script to /tmp; a full capped /tmp can block future bootstrap runs before tmp-evict can help. Stage the script under /workspace or /var/tmp instead. -->
<!-- codex: integration (medium): The current restic job backs up /workspace and does not exclude /workspace/.tmp.img; ephemeral tmp churn will be scanned/backed up unless the backup unit and any host snapshot policy explicitly exclude or accept it. -->

## Verification

1. **Loopback mount on each VM**:
   - `findmnt /tmp` → source `/workspace/.tmp.img`, fstype `ext4`, options include `loop,nodev,nosuid`.
<!-- codex: verification (low): findmnt may show /dev/loopN as SOURCE; add losetup -j /workspace/.tmp.img or losetup -no BACK-FILE "$(findmnt -no SOURCE /tmp)" to prove the backing file. -->
   - `df -h /tmp` → 12 GB total.
   - `stat /workspace/.tmp.img` → size 12 GiB (apparent), much less than 12 GiB allocated until used.
<!-- codex: verification (low): stat alone is ambiguous for sparse allocation; use du -h/du -B1 plus stat size/blocks so apparent size and allocated backing blocks are both checked. -->
2. **Hard cap test** (on one VM, controlled):
   - `sudo fallocate -l 11G /tmp/ballast` — succeeds.
<!-- codex: verification (low): Also run a smaller fill/write test as c4 or claude-agent, because sudo can consume ext4 reserved blocks and masks non-root ENOSPC behavior. -->
   - `sudo fallocate -l 2G /tmp/overflow` — **expected to fail** with `No space left on device`. Confirms ENOSPC surfaces, doesn't propagate to `/workspace`.
<!-- codex: verification (medium): This must also check df/du on /workspace and dmesg/journal for loop/ext4 I/O errors; with sparse backing, backing-filesystem ENOSPC is a different failure mode than guest /tmp ENOSPC. -->
   - `rm /tmp/ballast` — cleanup.
3. **Eviction watcher boundary tests** (on `claude-worker-1`):
   - Plant 10 sentinel dirs at staggered mtimes, total ~7 GB (well above 60 %): `for i in 1 2 3 4 5 6 7 8 9 10; do mkdir /tmp/evict-test-$i; dd if=/dev/zero of=/tmp/evict-test-$i/blob bs=1M count=700 status=none; touch -d "$i hours ago" /tmp/evict-test-$i; done`.
<!-- codex: verification (low): 10*700MiB is about 6.8GiB, which is only ~57% of a 12GiB filesystem before ext4 overhead; increase the fixture if the test must be reliably above 60%. -->
   - Run `sudo /usr/local/sbin/tmp-evict`.
   - Expect: oldest dirs deleted first; final `df` shows `/tmp` < 50 %; `journalctl -u tmp-evict.service -n 30` shows the deletion log.
<!-- codex: verification (high): Add a negative test with an active writer/open fd inside an old top-level directory; this is the most likely false-positive deletion path for parent-mtime LRU. -->
   - Confirm IPC paths NOT deleted (`/tmp/tmux-*`, `/tmp/.X11-unix`, etc. if any exist).
   - Confirm `zz-tmp-keep.conf` entries NOT deleted (plant `/tmp/sentinel-keep` 24 h old, add `x /tmp/sentinel-keep` to `zz-tmp-keep.conf`, re-run).
4. **Timer cadence**: `systemctl list-timers tmp-evict.timer` shows `OnCalendar=...` next trigger within 5 min. After it fires, `journalctl -u tmp-evict.service -n 5` shows clean exit on idle (no-op when `/tmp` < 60 %).
<!-- codex: correctness (low): tmp-evict.timer uses OnBootSec/OnUnitActiveSec, not OnCalendar; list-timers will show NEXT/LEFT/LAST/PASSED/UNIT/ACTIVATES, but not an OnCalendar expression. -->
5. **No-tmux-orphan migration**: post-migration on one VM, check that the user's tmux session is reachable on first SSH (i.e. `tmux ls` returns the bootstrap-style session, not `error connecting`). Then ssh into another VM and verify the same.
6. **Time-based backstop still works**: `systemd-tmpfiles --cat-config | grep -E '^[dDq] /tmp'` shows `d /tmp ... 8h` is still the effective rule.
<!-- codex: verification (low): This grep can also match Debian's q /tmp rule and does not prove effective precedence; grep specifically for /etc/tmpfiles.d/00-tmp-retention.conf's d /tmp 1777 root root 8h rule and run a sentinel aging test. -->
7. **Cross-VM identity**:
   - sha256 of `/usr/local/sbin/tmp-evict` matches across all 4 VMs.
   - sha256 of `tmp-evict.service` + `tmp-evict.timer` matches.
   - All 4 fstab lines reference `/workspace/.tmp.img`.
   - All 4 `tmp-evict.timer`s are `enabled` + `active`.
<!-- codex: verification (medium): Cross-VM checks should include image owner/mode, parent directory protections, mkfs/tune2fs parameters, loop backing file, fstab options/passno, and absence of stale bind lines. -->
8. **24-hour soak**: T+24 h, all 4 VMs `df -h /tmp` < 60 %; `journalctl -u tmp-evict.service --since '24h ago' | grep -c 'evicted'` shows actual eviction activity if there was real load (zero is also fine if traffic was light).
9. **Idempotency**: re-running the bootstrap template against a fixed VM yields no observable change. `cmp -s` guards skip writes; the loopback-image existence check skips re-creation; the fstab grep skips line addition.
<!-- codex: edge-case (medium): Idempotency should include partial-failure states: old bind fstab still present, image exists but wrong type/size/owner, image attached to a loop device, /tmp mounted from root, tmp-evict half-installed, and /workspace/.tmp non-empty. -->

## Out of scope

- **Switching to tmpfs `/tmp`**: would tie `/tmp` to RAM; 6 GiB minus k8s/agents leaves too little. Loopback gives us the isolation + cap without the RAM tax. Tmpfs documented as an alternative but not pursued.
- **Prometheus alert on `/tmp` fill**: now meaningful since `/tmp` is its own device in node-exporter's view. But the claude-worker VMs aren't yet scraped by the kube-prometheus-stack node-exporter DaemonSet (the rdxa k3s hosts ARE, the Incus VMs inside them are NOT). That coverage gap is a separate workstream — same one called out at the end of the 2026-05-24 plan. This plan stays focused on system-side controls; the alert is the next thing to build once VM scraping lands.
- **Per-tool `$TMPDIR` redirection (e.g. forge → `/workspace/forge-tmp`)**: would shift the load off `/tmp` entirely for known-leaky tools. Requires application/agent cooperation; doesn't replace `/tmp` discipline.
- **Resizing the loopback image online**: noted in design but not part of the initial cutover. Would be its own short procedure (`truncate -s NEW + e2fsck -f + resize2fs`); worth scripting if we end up adjusting the cap frequently.
<!-- codex: correctness (medium): Even as out-of-scope guidance, this procedure is unsafe as written for a mounted image because e2fsck is offline-only. Document separate online-grow and offline-shrink procedures. -->
- **Eliminating the time-based backstop** (`systemd-tmpfiles-clean.timer` + `d /tmp 8h`): redundant once the size watcher proves stable. Keep both for now; collapse later once we have data showing the watcher catches everything.

<!-- codex-review-status: complete -->
