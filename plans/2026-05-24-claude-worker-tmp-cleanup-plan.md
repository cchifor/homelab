# claude-worker /tmp cleanup — fix recurring root-fs exhaustion

## Context

`claude-worker-1` hit 31 GB root fs at 100% full on 2026-05-23. Root cause:
400 leftover `/tmp/forge-dry-*` directories (~396 MB each, ~17 GB total) from
`forge` dry-runs that don't self-clean. Manual `rm -rf` recovered the space
that day; this plan prevents recurrence.

A surprising prior-art discovery on the VM:
`/etc/tmpfiles.d/clean-test-residue.conf` already exists (written by the
current bootstrap template at line 101 of
`platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl`) with rules
that LOOK like they should handle this:

```
d /tmp/forge-*      1777 root root 1d  -
d /tmp/forge-dry-*  1777 root root 1d  -
d /tmp/pytest-*     1777 root root 1d  -
d /tmp/snap_*       1777 root root 1d  -
```

But these rules are **semantically wrong** for the goal:

- `d <path> <age>` cleans **files inside** the directory matching `<path>`
  older than `<age>`. It does NOT delete the parent directory itself.
- Each `forge --dry-run` creates a brand-new `/tmp/forge-dry-XXX/` with
  396 MB of fresh `node_modules` etc. Contents are <1 day old → nothing
  meets the age threshold → cleaner does nothing.
- Debian 12's default `/usr/lib/tmpfiles.d/tmp.conf` has
  `D /tmp 1777 root root -` (no age field = no time-based cleanup), so
  there is **no native systemd backstop** that removes old `/tmp/*` entries
  — they accumulate forever absent our intervention.

systemd-tmpfiles has no native syntax for "delete this parent dir if it
itself hasn't been modified in N days" — the `r`/`R` types don't accept an
age field. So the systemd-tmpfiles.d approach is a dead end for this shape
of cleanup; we need a small script.

The bad config block is in the BOOTSTRAP TEMPLATE, so any VM that ran the
current bootstrap revision has the file. Verification will confirm
presence on all four (`claude-worker-1` has it for sure from the
2026-05-23 incident; expect 2..4 too from the 2026-05-22 bootstrap re-run).

Plus: the user explicitly declined the systemd-tmpfiles guard on 2026-05-23
("just clean now"). This plan revisits that decision now that we know the
existing systemd-tmpfiles.d block is ineffective.

### Capacity math (why hourly, not daily)

Observed at the 2026-05-23 incident: 400 dirs over 3 days = **~130
dirs/day × 396 MB ≈ 52 GB/day produced**. A daily cron + 24 h retention
would accumulate up to a full day's worth of residue between sweeps —
fits zero times in a 31 GB root fs. Hourly cron + 2 h retention bounds
peak residue at roughly 2 h × (5–6 dirs/h avg) × 396 MB ≈ **~5 GB** at
sustained average rates, with significant headroom for bursts. Sustained
burst rate above ~13 GB/h would still fill root between cron ticks; that
is a forge-side problem (out of scope here) and would warrant the
Prometheus alert noted in Out of scope.

The shorter (`/tmp/pytest-of-*`, `/tmp/snap_*`) patterns have much smaller
footprints and are not the load shape that broke the box, so they keep a
24 h retention.

## Approach

Replace the ineffective `clean-test-residue.conf` (in both the bootstrap
template and on the running VMs) with an **hourly** cron script that does
what tmpfiles can't: delete the parent directories themselves when they
haven't been touched recently.

### 1. New `/etc/cron.hourly/clean-tmp-residue` script

```bash
#!/bin/sh
# Hourly removal of known leaky test/scaffold directories under /tmp.
# Run as root via /etc/cron.hourly (Debian default 17 min past each hour,
# via cron / anacron).
#
# Replaces /etc/tmpfiles.d/clean-test-residue.conf which used the `d` type
# — that only cleans CONTENTS of matching directories, not the directories
# themselves, so the outer /tmp/forge-dry-XXX scaffolds accumulated
# indefinitely (2026-05-23 incident: 400 dirs, 17 GB, root fs 100% full).
#
# Each pattern is removed only if the directory mtime is older than the
# per-pattern threshold. find is GNU findutils (Debian default), -maxdepth
# is a GNU/BSD extension (not POSIX). rm --one-file-system refuses to
# cross mount boundaries — a safety belt for root running rm under /tmp.
#
# Caveat (parent-dir mtime): mtime updates only on entries added/removed
# at the dir's top level, not on nested writes. A dry-run that finished
# populating >2 h ago is fair game; a still-active scaffold whose top
# level was last modified within 2 h is preserved. forge dry-runs are
# write-once scaffolds (populate, then abandoned), so this trade-off is
# acceptable in practice. Anything you want to keep, copy out before the
# next cron tick or move out of /tmp.

set -eu

clean() {
  pattern="$1"
  threshold_min="$2"
  # Preview targets to stdout (captured by cron → MAILTO if configured).
  # `find ... || true` only on the discovery step so a transient EACCES
  # on a sibling /tmp entry doesn't abort the whole hourly run; the
  # actual `rm` is allowed to fail loudly so cron mails the operator.
  targets=$(find /tmp -maxdepth 1 -name "$pattern" -type d -mmin "+$threshold_min" -print 2>&1 || true)
  [ -z "$targets" ] && return 0
  echo "$targets" | sed 's/^/clean-tmp-residue: deleting /'
  echo "$targets" | xargs -r rm -rf --one-file-system
}

clean 'forge-dry-*'   120     # 2 h — high-volume leak (~130/day × 396 MB)
clean 'pytest-of-*'   1440    # 24 h — small footprint, conservative
clean 'snap_*'        1440    # 24 h — small footprint, conservative
```

Notes:

- **Drops `/tmp/forge-*`** — `forge-dry-*` is the known leak; the broader
  `forge-*` was unnecessary scope expansion.
- **`-mmin` not `-mtime`** — granularity in minutes is what we need
  (`-mtime +0` means strictly >24 h, too coarse for the 2 h forge-dry
  rule). `-mmin +120` = strictly more than 120 minutes on Debian/GNU
  findutils. Verification step 2 plants sentinels at the boundary to
  confirm the threshold behaves as documented on the actual VM.
- **No `-depth`** — it was a no-op with `-maxdepth 1`; `rm -rf` handles
  the recursive delete.
- **No blanket `2>/dev/null` or `|| true` on the delete** — would hide
  real failures from cron's MAILTO. Stderr from `find` discovery is
  tolerated; `xargs … rm` failures surface normally.
- **`--one-file-system`** — defensive: refuse to follow nested mount
  points if a future scratch tool ever mounts something under `/tmp`.
- **`set -eu`** — fail loud on undefined vars or unexpected errors.

Mode `0755`, owned `root:root`.

### 2. Replace the bad block in the bootstrap template, not just remove the file

`platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl` lines 100-107
currently write `/etc/tmpfiles.d/clean-test-residue.conf` (the ineffective
file). We **replace that block** with one that:

- Installs `/etc/cron.hourly/clean-tmp-residue` via a sha256 compare-then-
  replace pattern (`cmp -s <new> <existing> || install -m 0755 -o root
  -g root <new> <dst>`), so a no-op bootstrap re-run leaves the file's
  mtime unchanged.
- Deletes `/etc/tmpfiles.d/clean-test-residue.conf` if it still exists
  from a prior bootstrap revision (`rm -f`).

Same idempotency style as elsewhere in the bootstrap (mountpoint guards,
blkid label checks).

### 3. One-shot apply across the four VMs

After the template change is committed, do NOT trigger a full bootstrap
re-run via `tofu apply` — that's disruptive (kills tmux sessions, brief
k3s reconverge). Instead:

1. **Preview** on each VM: `find /tmp -maxdepth 1 -name 'forge-dry-*'
   -type d -mmin +120 -print` so the operator sees what would be
   deleted before any destructive action.
2. **Push** `/etc/cron.hourly/clean-tmp-residue` directly via SSH +
   `install -m 0755 -o root -g root`.
3. **Remove** the stale `/etc/tmpfiles.d/clean-test-residue.conf` where
   present (expected: all four VMs).
4. **Run the script once** to validate; capture stdout (it prints the
   target list).

Total <30 s per VM; no service disruption.

### Heads-up: `script_sha` trigger consequence

Editing the bootstrap template changes the SHA Terraform uses in
`null_resource.claude_worker_incus_bootstrap`'s trigger. The next
**non-targeted** `tofu plan/apply` will plan a replacement for all four
`claude_worker_incus_bootstrap[*]` resources → re-runs the bootstrap →
**rebuilds each VM's tmux session** (any open work in tmux is lost).

The bootstrap itself is idempotent and the rebuild is fast (~16 s
observed during the 2026-05-22 apply). Same trade-off the user accepted
on 2026-05-22 for the previous bootstrap re-run.

## Critical files

- `platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl` — REPLACE
  the existing bad tmpfiles.d write block at line 101 with the cron
  install + stale file removal. Same idempotent-write pattern used
  elsewhere in the script.
- `<runtime only>` `/etc/cron.hourly/clean-tmp-residue` on each of
  claude-worker-1..4 — the working artefact. Verification confirms
  presence on all four.
- `<runtime only>` removal of `/etc/tmpfiles.d/clean-test-residue.conf`
  from every VM that has it (expected: all four, since the template
  block has been deployed since the 2026-05-22 bootstrap re-run).

## Verification

1. **Script syntax**: `sh -n /etc/cron.hourly/clean-tmp-residue` exits 0.
2. **Boundary tests on the actual VM** (claude-worker-1):
   - Sentinel A — should be DELETED (just over 2 h):
     `mkdir /tmp/forge-dry-sentinel-old &&
      touch -d '2 hours 5 minutes ago' /tmp/forge-dry-sentinel-old`.
   - Sentinel B — should be KEPT (just under 2 h):
     `mkdir /tmp/forge-dry-sentinel-young &&
      touch -d '1 hour 55 minutes ago' /tmp/forge-dry-sentinel-young`.
   - Sentinel C — should be DELETED, demonstrates the documented
     parent-mtime in-flight risk (a stale-looking parent gets
     swept even when content nested inside is fresh):
     ```
     mkdir -p /tmp/forge-dry-sentinel-mixed/sub
     echo init > /tmp/forge-dry-sentinel-mixed/sub/file
     touch -d '3 hours ago' /tmp/forge-dry-sentinel-mixed   # parent only
     echo update >> /tmp/forge-dry-sentinel-mixed/sub/file  # nested write
     ```
     After this, parent mtime = 3 h ago (matches `-mmin +120`),
     but `sub/file` mtime is fresh. The cleaner uses parent mtime
     only, so C is deleted. Operator takeaway: don't leave
     long-lived nested work under `/tmp/forge-dry-*` — copy out
     anything to keep, or stage it under `/workspace/$USER/`.
   - Run `sudo /etc/cron.hourly/clean-tmp-residue`.
   - Expect: A and C deleted, B preserved.
3. **Cron pickup (Debian 12 specifics)**:
   - `systemctl is-active cron` → `active`.
   - `dpkg -s cron anacron 2>&1 | grep '^Status'` → both `installed`.
   - `run-parts --test /etc/cron.hourly | grep clean-tmp-residue` →
     prints the script path (proves filename has no invalid chars that
     would skip it).
   - `grep -E '^(@hourly|17 \*)' /etc/crontab /etc/anacrontab 2>/dev/null`
     → confirms hourly dispatch.
4. **Cross-VM presence** on `192.168.0.141..144`:
   - `/etc/cron.hourly/clean-tmp-residue` exists with mode `0755`,
     owner `root:root`, sha256 matching the canonical script.
   - `/etc/tmpfiles.d/clean-test-residue.conf` does NOT exist.
   - `run-parts --test /etc/cron.hourly` includes the script on each
     of the four.
5. **Root fs not regressed**: `df -h /` on each VM shows comfortable
   free space immediately after the one-shot apply (currently ~17 GB
   free on claude-worker-1 post-2026-05-23-cleanup; should stay above
   ~10 GB across normal forge dry-run rates per the capacity math in
   Context).
6. **Post-deploy monitoring check (T+24 h)**: re-check `df -h /` on
   all four VMs the day after deploy. If any VM crossed 80 % usage,
   the cleaner isn't running or the burst rate exceeded the design
   envelope — escalate (would justify the deferred Prometheus alert).
7. **Idempotency (content/mode/owner, not mtime)**: re-running the
   bootstrap template against an already-fixed VM yields no change in
   the script's sha256, mode, or owner. mtime is allowed to move if
   the bootstrap pipeline ever re-installs from a temp file — the
   `cmp -s` guard skips the install when content matches, so mtime
   should be stable too in practice, but the formal acceptance
   criterion is content/mode/owner stability.

## Out of scope

- **Fixing forge to clean up after itself**: forge's dry-run leaving
  396 MB scaffolds is the real bug, but it's an upstream concern. The
  cron script is a contention guard, not a root-cause fix.
- **Tightening the global `/tmp` retention from 10 d to e.g. 3 d**: the
  default Debian rule has no age (`D /tmp 1777 root root -`), so the
  baseline retention is "until you reboot or until something deletes it".
  Tightening would catch other unknown leaks but risks deleting
  legitimate scratch dirs the user explicitly wants (e.g.
  `/tmp/rust-repro`). Stay pattern-scoped.
- **Prometheus alert for root fs >85 %**: noted as a separate
  improvement worth doing later; not gating this fix. Would have caught
  the 2026-05-23 incident at ~26 GB instead of waiting for 31 GB /
  100 %. Also serves as the secondary monitoring net if the cleaner's
  cron MAILTO is unconfigured or unread.
- **Moving `/tmp` to `/workspace` or tmpfs**: bigger change with
  cross-cutting side effects (tmpfs caps at RAM size; bind-mount changes
  `/tmp` semantics across reboots). Deferred unless leaks recur after
  this fix.

<!-- codex-review-status: finalized -->
