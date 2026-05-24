# claude-worker /tmp cleanup — generic /tmp hygiene, not per-tool patches

## Context

`claude-worker-1` hit 31 GB root fs at 100% full on 2026-05-23. The proximal
cause was 400 leftover `/tmp/forge-dry-*` scaffolds (~396 MB each, ~17 GB
total) from `forge --dry-run` invocations that don't self-clean. Manual
`rm -rf` recovered the space that day.

**`forge-dry-*` is a symptom, not the disease.** The same class of bug
will recur tomorrow under a different name — `cargo-target-XXX`,
`webpack-cache-XXX`, `vite-build-XXX`, any tool that writes scratch to
`/tmp` and forgets to clean up. A per-pattern allowlist of "known leaks"
is hostile to maintenance and won't catch the next pattern.

The right framing is the Unix social contract for `/tmp`, which has been
in place since the 80s: **`/tmp` is ephemeral, machine-wipeable scratch.
Anything in it has no guaranteed lifetime.** Distros enforce this with
periodic aging. Tools are expected to either clean up after themselves or
treat `/tmp` content as disposable. Our problem is that the system layer
of that contract isn't being enforced on these VMs:

- Debian 12 ships `/usr/lib/tmpfiles.d/tmp.conf` with
  `q /tmp 1777 root root -` (the `-` age means **no time-based cleanup**).
  Fedora/RHEL ship `D /tmp 1777 root root 10d` by default. Debian
  deliberately leaves `/tmp` retention to the operator.
- The bootstrap template tried to add a guard via
  `/etc/tmpfiles.d/clean-test-residue.conf` (lines 100-107 of
  `platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl`), but the
  rule type is semantically wrong: `d /tmp/forge-dry-* 1d` cleans
  **contents inside** matching directories, not the directories
  themselves. The outer `forge-dry-XXX/` scaffolds accumulate forever.

So we have two compounding bugs: leaky applications + no system-side
retention. We can only fix the second one in this repo.

### Capacity math (drives the cadence + cleanup-target decision)

Observed at 2026-05-23: 400 dirs over 3 days = **~130 dirs/day × 396 MB
≈ 52 GB/day produced** at the peak observed rate. Bursts can be higher.

Available headroom on each VM, accounting for what already lives on
each filesystem:

| Filesystem | Total | Used (now) | Available | Notes |
|---|---|---|---|---|
| `/` (root, ext4)        | 31 GB | ~14 GB | ~17 GB | Distro + `/home/c4` (~7 GB) + caches |
| `/workspace` (ext4)     | 47 GB | ~22 GB | ~25 GB | Already bind-mounted on `/var/lib/docker` + `/var/lib/containerd`; also holds `/workspace/$USER` work |

So if `/tmp` moves to `/workspace`, the realistic budget for `/tmp` is
**~25 GB, not 47 GB**. Hourly cleanup with 12 h retention bounds peak
`/tmp` residue at ~12 h × 2 GB/h avg ≈ **~24 GB** — fits but very
tightly. Tightening to 8 h cuts that to ~16 GB and gives back ~9 GB of
safety margin. Going to 6 h gives ~12 GB peak and 13 GB margin.

This plan uses **`/tmp` on `/workspace` + 8 h retention + hourly
cleanup tick** (the 12 h figure from the earlier draft was too close
to the workspace ceiling once Docker's share is accounted for). If the
burst rate ever exceeds ~25 GB / 8 h sustained, no system-layer change
saves us — that becomes a forge-side problem with monitoring catching
it before catastrophic failure.

## Approach — four-layer defense (Prometheus monitoring deferred — see Out of scope)

### Layer 1 — Aggressive `/tmp` aging via standard `systemd-tmpfiles`

Replace the broken `clean-test-residue.conf` with a single generic rule
that ages out **everything** in `/tmp` not modified in the last 8 hours,
**with explicit exclusions** for the well-known IPC/runtime paths that
must survive cleanup regardless of mtime:

```
# /etc/tmpfiles.d/00-tmp-retention.conf
#
# IPC/runtime paths — preserve regardless of mtime. Order matters here
# only conceptually (systemd-tmpfiles applies x rules globally); listing
# the excludes first keeps the intent obvious to a future reader.
# These mirror what /usr/lib/tmpfiles.d/tmp.conf already exempts and
# add userspace IPC dirs that the upstream defaults don't cover.
x /tmp/.X11-unix
x /tmp/.ICE-unix
x /tmp/.font-unix
x /tmp/.Test-unix
x /tmp/.XIM-unix
x /tmp/systemd-private-*
x /tmp/tmux-*
x /tmp/ssh-*

# Aggressive aging for everything else — 8 h retention. Pattern-agnostic;
# catches all current and future leaky scratch dirs without enumerating
# tool names.
d /tmp 1777 root root 8h
```

The `d` type with `8h` age tells `systemd-tmpfiles --clean` to:
- Walk `/tmp` recursively.
- Skip anything matched by an `x` rule.
- Delete any file/dir whose mtime is older than 8 h.
- Remove empty parent dirs in `/tmp` afterward (this is what eventually
  reaps `forge-dry-XXX/` once its contents are aged out).
- Preserve `/tmp` itself.

This is the canonical Linux mechanism. No custom script. No per-tool
patterns. The verification step plants three sentinels (delete, keep,
keep-via-exclude) to prove all three behaviors.

### Layer 2 — Hourly cleanup tick (override the daily default)

`systemd-tmpfiles-clean.timer` runs daily by default (~17 min after the
machine has been up >15 min, then every 24 h). That's too slow for our
capacity envelope. Override with a drop-in:

```
# /etc/systemd/system/systemd-tmpfiles-clean.timer.d/hourly.conf
[Timer]
# Reset upstream's daily OnBootSec / OnUnitActiveSec and switch to a
# wall-clock hourly cadence. Layer-1's 8 h retention plus this hourly
# tick bounds peak /tmp residue at ~8 h of bursts.
OnBootSec=
OnUnitActiveSec=
OnCalendar=hourly
```

The bootstrap does `systemctl daemon-reload && systemctl enable --now
systemd-tmpfiles-clean.timer` to (a) pick up the override and (b)
ensure the timer is actually enabled. `enable --now` is idempotent and
guards against the case where the timer was disabled out-of-band.

### Layer 3 — Move `/tmp` to `/workspace/.tmp`

Bind-mount `/tmp` onto `/workspace/.tmp` so `/tmp` pressure no longer
threatens the 31 GB root fs. `/workspace` is the 47 GB block volume
already mounted on each VM (already used for `/var/lib/docker` +
`/var/lib/containerd` — same pattern).

Wire via `/etc/fstab`:

```
/workspace/.tmp  /tmp  none  bind,nodev,nosuid,nofail,x-systemd.requires=/workspace  0  0
```

- `bind` — bind mount onto an existing dir.
- `nodev,nosuid` — defense in depth on a world-writable persistent
  scratch path: no device-special files, no suid binaries. Matches the
  hardening systemd's `tmp.mount` applies for tmpfs `/tmp`.
- `nofail` — a missing `/workspace` doesn't drop boot into emergency
  mode.
- `x-systemd.requires=/workspace` — ensures `/workspace` is mounted
  first, both on first boot and on every subsequent boot (systemd
  generator translates this into an `After=`/`Requires=` edge in the
  generated mount unit). Verification step 4 confirms this with
  `findmnt -no OPTIONS /tmp` and a reboot test.

### Layer 4 — User-editable exclusions for opt-in long-lived scratch

8 h retention sweeps things like `/tmp/rust-repro`, `/tmp/mutmut-pr-gate`
that the user actively keeps for multi-day work. systemd-tmpfiles has a
first-class mechanism: the `x` rule type (ignore path).

```
# /etc/tmpfiles.d/zz-tmp-keep.conf
#
# Operator-editable exclusions. Anything listed here is excluded from
# /tmp cleanup regardless of age. Use sparingly — /tmp is by convention
# ephemeral; long-lived scratch belongs under /workspace/$USER/ instead.
# Filename prefix "zz-" ensures these rules load AFTER 00-tmp-retention.

# Examples (commented out by default):
# x /tmp/rust-repro
# x /tmp/mutmut-pr-gate
```

The bootstrap writes this file only if absent (`[ -f ... ] || install
...`) so operator edits survive subsequent bootstrap re-runs.

## One-shot apply across the four VMs (live migration)

After the bootstrap-template change is committed, do NOT trigger a full
`tofu apply` (disruptive — see Heads-up below). Per-VM, in this order:

1. **Pre-flight**:
   - `du -sx --max-depth=1 /tmp | sort -h` — capture what's in `/tmp`
     today.
   - `df -h /workspace` — confirm at least 5 GB free on `/workspace`
     beyond what `/tmp` currently uses.
   - Operator notice: anything in `/tmp` that the user wants to keep
     should be `mv`'d to `/workspace/$USER/` BEFORE running this
     procedure. The migration drops existing root-fs `/tmp` content.
2. **Stage**:
   - `mkdir -p /workspace/.tmp && chmod 1777 /workspace/.tmp`.
3. **Quiesce processes that hold `/tmp` open** (best-effort, optional):
   - For tmux specifically (sockets are in `/tmp/tmux-1000/` and would
     be preserved by Layer 1, so this is just a precaution): consider
     `tmux kill-server` if you're OK losing sessions — they get
     rebuilt by the bootstrap's tmux setup anyway.
   - The bootstrap does NOT do this automatically. Operator-driven.
4. **Atomic swap** (replaces the prior `cp -a` approach):
   - `mv /tmp /tmp.preswap` (rename within the root fs — inodes
     unchanged, open file handles still valid against the renamed
     path).
   - `mkdir -p /tmp && chmod 1777 /tmp`.
   - Add the fstab line.
   - `systemctl daemon-reload` so systemd picks up the new fstab
     entry (its generator turns it into a mount unit with the right
     `x-systemd.requires=` edges).
   - `mount /tmp`.
   - Verify: `findmnt /tmp` → shows `/workspace/.tmp`.
5. **Reclaim shadow space** (run after a brief settle window, e.g.
   1 min, so any open handles can be checked):
   - `lsof /tmp.preswap 2>&1 | tail -n +2 | head -20` — if `lsof` is
     installed, list open handles. (Skip if not present; the
     procedure doesn't depend on it.)
   - `rm -rf /tmp.preswap` — reclaims the root-fs space. This is
     critical; without this step, the root-fs `/tmp` content stays
     charged to `/`.
6. **Install Layer 1**: write `/etc/tmpfiles.d/00-tmp-retention.conf`;
   delete the stale `/etc/tmpfiles.d/clean-test-residue.conf`.
7. **Install Layer 2**: drop the timer override; `systemctl
   daemon-reload && systemctl enable --now
   systemd-tmpfiles-clean.timer`.
8. **Install Layer 4**: write the (empty-by-default)
   `zz-tmp-keep.conf` template if absent.
9. **Sanity sweep with audit log**:
   - `systemd-tmpfiles --cat-config` → confirm rules loaded (replaces
     the original plan's `--dry-run`, which isn't supported on systemd
     252).
   - `sudo systemd-tmpfiles --clean 2>&1 | tee
     /var/log/tmp-cleanup-initial.log` — captures what was deleted on
     the first sweep. Review before clearing the log.

Total <3 min per VM; no service disruption beyond what the operator
chooses to do in step 3.

## Heads-up — `script_sha` trigger consequence

Editing the bootstrap template changes the SHA Terraform uses in
`null_resource.claude_worker_incus_bootstrap`'s trigger. The next
**non-targeted** `tofu plan/apply` will plan a replacement for all
four `claude_worker_incus_bootstrap[*]` resources → re-runs bootstrap
→ rebuilds each VM's tmux session (~16 s per VM observed on
2026-05-22).

Bootstrap is idempotent; this just means open tmux work is lost
across the apply. Same trade-off accepted on 2026-05-22.

## Critical files

- `platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl` —
  REPLACE the existing bad `clean-test-residue.conf` write block at
  line 101 with:
  1. `install`-from-content writes for the three new config files
     (`00-tmp-retention.conf`, `zz-tmp-keep.conf` if absent, timer
     drop-in), using `cmp -s` + `install` for content-stable
     idempotency.
  2. `rm -f /etc/tmpfiles.d/clean-test-residue.conf`.
  3. fstab line for `/tmp` bind (idempotent: only add if not already
     present); on first install, do the atomic swap from § One-shot
     apply step 4 so freshly-provisioned VMs reach the same end state.
  4. `systemctl daemon-reload` + `systemctl enable --now
     systemd-tmpfiles-clean.timer`.
  Mirrors existing idempotent-write patterns (`mountpoint -q` guards,
  `cmp -s + install`).
- `<runtime only>` per-VM `/etc/tmpfiles.d/00-tmp-retention.conf`,
  `/etc/tmpfiles.d/zz-tmp-keep.conf`,
  `/etc/systemd/system/systemd-tmpfiles-clean.timer.d/hourly.conf`,
  `/etc/fstab` line for `/tmp`, removal of
  `/etc/tmpfiles.d/clean-test-residue.conf`.

## Verification

1. **Rules loaded**:
   `systemd-tmpfiles --cat-config | grep -E '^(d|x) /tmp\b|^x /tmp/(\.X11-unix|tmux|ssh|systemd-private)'`
   shows both the `d /tmp ... 8h` rule and all five `x` exclusions.
2. **Timer enabled + scheduled**:
   - `systemctl is-enabled systemd-tmpfiles-clean.timer` → `enabled`.
   - `systemctl list-timers systemd-tmpfiles-clean.timer` → next
     trigger within the next hour, `Activates:
     systemd-tmpfiles-clean.service`.
   - `systemctl status systemd-tmpfiles-clean.timer | grep Drop-In`
     confirms `hourly.conf` is loaded.
   - `journalctl -u systemd-tmpfiles-clean.service -n 5 --since '2
     hours ago'` after the first scheduled tick → confirms the
     service actually ran (not just the timer fired).
3. **Boundary aging tests** on `claude-worker-1`:
   - Sentinel A — DELETED (>8 h old):
     `mkdir /tmp/sentinel-old && touch -d '9 hours ago'
     /tmp/sentinel-old`.
   - Sentinel B — KEPT (<8 h old):
     `mkdir /tmp/sentinel-young`.
   - Sentinel C — KEPT via exclude (>8 h old, but listed in `zz-`):
     `mkdir /tmp/sentinel-keep && touch -d '24 hours ago'
     /tmp/sentinel-keep`, then add `x /tmp/sentinel-keep` to
     `/etc/tmpfiles.d/zz-tmp-keep.conf`.
   - Sentinel D — KEPT via builtin exclude (mimics a tmux socket
     directory, >24 h old):
     `mkdir -p /tmp/tmux-1000 && touch -d '48 hours ago'
     /tmp/tmux-1000`.
   - Run `sudo systemd-tmpfiles --clean`.
   - Expect: A deleted; B, C, D all kept. Demonstrates Layer 1 + 4
     + builtin exclusions work end-to-end.
4. **`/tmp` is on `/workspace` with right options**, on each VM:
   - `findmnt /tmp` shows `/workspace/.tmp` as the source.
   - `findmnt -no OPTIONS /tmp | tr , '\n' | sort` → contains `bind`,
     `nodev`, `nosuid`.
   - `df /tmp` shows the 47 GB device, not the 31 GB root.
   - **Reboot persistence**: `sudo reboot`, wait for the VM to come
     back, re-run `findmnt /tmp` → still `/workspace/.tmp` with the
     same options. (If skipping the reboot, simulate with `systemctl
     daemon-reload && umount /tmp && mount /tmp` and re-check.)
5. **Cross-VM presence** on `192.168.0.141..144`:
   - Three config files exist with mode `0644`, owner `root:root`,
     sha256 of `00-tmp-retention.conf` and the timer drop-in matching
     canonical.
   - `clean-test-residue.conf` is absent.
   - `findmnt /tmp` shows `/workspace/.tmp` on each.
   - `systemctl is-enabled systemd-tmpfiles-clean.timer` →
     `enabled` on each.
6. **Post-deploy disk check (T+24 h)**: `df -h /` and `df -h
   /workspace` on all four VMs are well under 80 %. If any crossed
   80 %, the cleaner isn't running fast enough or the burst rate
   exceeded the design envelope — escalate (would justify the
   deferred Prometheus alert).
7. **Idempotency**: re-running the bootstrap template against a
   fixed VM yields no observable changes in the three config files'
   content, mode, or owner. `cmp -s` guard skips redundant writes so
   mtime is also stable in practice. Test:
   ```
   for f in /etc/tmpfiles.d/00-tmp-retention.conf \
            /etc/systemd/system/systemd-tmpfiles-clean.timer.d/hourly.conf; do
     sha256sum "$f"
   done
   ```
   Sha256 unchanged after a no-op bootstrap re-run.

## Out of scope

- **Prometheus disk-pressure alert** (was originally Layer 5):
  deferred to a separate plan. Verification showed claude-worker VMs
  at `192.168.0.141..144` are NOT scraped by the kube-prometheus-stack
  node-exporter DaemonSet — that only covers k3s nodes (k3s-server
  VM + the four rdxa hosts). Closing this gap requires either
  installing node-exporter inside each claude-worker VM and adding a
  scrape config, or a different agentless disk-pressure check
  (e.g. push from the bootstrap to a textfile collector). Worth
  doing — would have caught the 2026-05-23 incident before
  catastrophic — but it's a distinct workstream with its own
  scope/risks. Layers 1-4 here are valuable independently.
- **Fixing forge to clean up its dry-runs**: upstream concern. This
  plan contains damage at the system layer; the application-layer
  bug remains.
- **Switching `/tmp` to tmpfs (Fedora-style)**: would tie `/tmp` size
  to RAM (6 GiB per VM, minus k8s + Incus + agents ≈ 2-3 GiB
  available). Too tight for the observed 396 MB/run scaffolds running
  in parallel. Disk-backed `/tmp` on `/workspace` gives 25 GB
  headroom for no RAM cost.
- **Per-user `$TMPDIR`**: would isolate tools to a user-scoped scratch
  area, but requires application/agent cooperation (set `TMPDIR`
  before invoking forge etc.). Worth considering as a separate
  initiative; doesn't replace Layer 1.
- **Tightening `/var/tmp` from the 30 d default**: `/var/tmp` is
  designed for longer-lived scratch (survives reboot). Leave at
  upstream defaults.

<!-- codex-review-status: finalized -->
