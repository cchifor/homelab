# claude-worker /tmp cleanup — fix recurring root-fs exhaustion

## Codex Review

- The plan correctly identifies the `systemd-tmpfiles` semantic mismatch and keeps the mitigation scoped to known `/tmp` residue instead of globally shrinking `/tmp` retention.
- The main correctness risk is using the top-level directory mtime as proof a run is inactive; nested writes can continue without updating the parent directory mtime.
- The bootstrap integration needs tighter handling: remove the existing bad heredoc from the template, and account for Terraform's `script_sha` trigger causing a future bootstrap rerun.
- Verification should explicitly prove Debian 12 `find`, `cron`/`anacron`, and `run-parts` behavior on the actual VMs, including the `-mtime +0` boundary.
- Failure visibility and deletion safety need improvement: the proposed script suppresses real errors, uses a broader `forge-*` pattern than the known leak, and should preview targets before `rm -rf`.

## Context

`claude-worker-1` hit 31 GB root fs at 100% full on 2026-05-23. Root cause:
400 leftover `/tmp/forge-dry-*` directories (~396 MB each, ~17 GB total) from
`forge` dry-runs that don't self-clean. Manual `rm -rf` recovered the space
that day; this plan prevents recurrence.

A surprising prior-art discovery on the VM:
`/etc/tmpfiles.d/clean-test-residue.conf` already exists (created 2026-05-23
16:24) with rules that LOOK like they should handle this:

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
- The outer `/tmp/forge-dry-XXX` directories accumulate indefinitely until
  the default `D /tmp ... 10d` global rule kicks in (10-day floor).
<!-- codex: The plan later says Debian's tmp.conf is `D /tmp 1777 root root -`, so the default retention assumption is internally inconsistent. Verify the actual `/usr/lib/tmpfiles.d/tmp.conf` on Debian 12 before relying on a 10-day backstop. -->

systemd-tmpfiles has no native syntax for "delete this parent dir if it
itself hasn't been modified in N days" — the `r`/`R` types don't accept an
age field. So the systemd-tmpfiles.d approach is a dead end for this shape
of cleanup; we need a small script.

The file is present on `claude-worker-1` only (manually authored during the
2026-05-23 incident). The other three VMs likely don't have it and rely on
the default 10-day `D /tmp` cleaner. Same forge-dry pattern would have hit
them next.
<!-- codex: This should be verified on all four VMs, not assumed. The current bootstrap template also contains the bad tmpfiles block, so any VM that has run that template revision may recreate or already have the file. -->

Plus: the user explicitly declined the systemd-tmpfiles guard on 2026-05-23
("just clean now"). This plan revisits that decision now that we know the
existing systemd-tmpfiles.d file is ineffective.

## Approach

Replace the ineffective `clean-test-residue.conf` with a daily cron script
that does what tmpfiles can't: delete the parent directories themselves
when they haven't been touched in 24 h. Add the same logic to the bootstrap
template so all four claude-worker VMs (and any future rebuilds) get it
automatically.
<!-- codex: Directory mtime is only updated when entries directly inside that directory change, not when files nested under it are modified. A long-running job can still be active while the top-level `/tmp/forge-dry-*` or `/tmp/pytest-of-*` directory looks older than 24 h. -->
<!-- codex: A 24 h daily cleaner only prevents recurrence if residue generation stays below available root headroom within a day. Add a quick capacity check based on observed dry-run rate, because 396 MB per run can fill 10 GB in roughly 26 runs before the next cron pass. -->

### 1. New `/etc/cron.daily/clean-tmp-residue` script

```bash
#!/bin/sh
# Daily removal of known leaky test/scaffold directories under /tmp.
# Run as root via /etc/cron.daily (Debian default 06:25 local).
# Bash-shipped `find -maxdepth -mtime` is portable POSIX-ish and avoids
# the tmpfiles.d "d <path> <age>" pitfall — that type only cleans CONTENTS
# of a matching directory, not the directory itself, so the outer
# /tmp/forge-dry-XXX scaffolds accumulated indefinitely (2026-05-23
# incident: 400 dirs, 17 GB, root fs 100% full).
#
# Each pattern is removed only if the directory hasn't been modified in
# the last 24 h, so in-flight runs are safe. The -depth ordering ensures
# children are unlinked before the parent.

set -e

for pattern in \
  '/tmp/forge-*'       \
  '/tmp/forge-dry-*'   \
  '/tmp/pytest-of-*'   \
  '/tmp/snap_*'        ;
do
  find /tmp -maxdepth 1 -name "$(basename "$pattern")" -type d -mtime +0 -depth -exec rm -rf {} + 2>/dev/null || true
done
```
<!-- codex: `find` is not Bash-shipped, and `-maxdepth` is not POSIX; it is fine for Debian findutils but should be stated as a Debian/GNU find dependency. Also verify the actual `-mtime +0` boundary on target Debian 12 rather than depending on cross-implementation behavior. -->
<!-- codex: `/tmp/forge-*` already matches `/tmp/forge-dry-*` and expands the deletion scope beyond the known leak. Prefer the narrow known-leaky pattern unless there is evidence all top-level `forge-*` scratch directories are disposable. -->
<!-- codex: With `-maxdepth 1`, `-depth` does not make children get visited by `find`; `rm -rf` performs the recursive deletion. The comment overstates the safety property and may hide the parent-mtime race described above. -->
<!-- codex: Running root `rm -rf` over names in world-writable `/tmp` deserves a target preview and possibly `--one-file-system` on Debian/GNU rm. This reduces surprises if a matched directory contains nested mount points or an unexpected owner/content shape. -->

- Mode `0755`, owned `root:root`.
- Exits non-zero suppressed (`|| true`) so one missing pattern doesn't
  abort the others; cron's own error log still captures real failures.
<!-- codex: No-match `find` exits successfully, so `|| true` is not needed for missing patterns. Combined with `2>/dev/null`, it hides real failures from cron instead of logging them. -->

### 2. Delete the broken `/etc/tmpfiles.d/clean-test-residue.conf`

It's actively misleading (looks like protection that doesn't exist).
Removing it leaves the default `D /tmp 1777 root root -` from
`/usr/lib/tmpfiles.d/tmp.conf` plus the new cron script.
<!-- codex: This default-rule description conflicts with the earlier "10-day floor" statement. Capture the actual target file contents in verification and avoid relying on contradictory tmpfiles behavior. -->

### 3. Hook into the bootstrap template

In `platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl`, add a new
section after the existing tmux setup that:

- Writes `/etc/cron.daily/clean-tmp-residue` with the script body above
  (heredoc; idempotent — same content every run, no diff).
- Removes `/etc/tmpfiles.d/clean-test-residue.conf` if present.

Idempotent: re-runs of the bootstrap converge to the same file state.
<!-- codex: The current template already writes `/etc/tmpfiles.d/clean-test-residue.conf` near the `gh-actions-fleet` helper, so the plan must explicitly replace that existing heredoc rather than only adding a later removal. Plain `cat >` rewrites also change mtime on every bootstrap, so "mtime stable" verification will fail unless the write is compare-and-replace or uses `install` from a temp file only on content changes. -->

### 4. One-shot apply across the four VMs

After the template change is committed, do NOT trigger a full bootstrap
re-run (that's disruptive — kills tmux sessions). Instead, push the cron
file directly to all four VMs via SSH, run it once to validate, and
delete the stale tmpfiles.d entry. Total <30 s per VM, no service
disruption.
<!-- codex: Changing the bootstrap template changes the Terraform `script_sha` trigger, so the next normal `tofu apply` will still plan a `null_resource` replacement and rerun bootstrap. Decide whether that future rerun is acceptable, make the bootstrap non-disruptive enough, or document how state will be reconciled. -->
<!-- codex: Before the one-shot script run, include a `find ... -print` preview on each VM and review the target list. That catches broad-pattern mistakes before root recursively deletes anything under `/tmp`. -->

## Critical files

- `platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl` — new section
  for cron script install + stale tmpfiles cleanup. Mirrors existing
  idempotent-write patterns elsewhere in the script.
- `<runtime only>` `/etc/cron.daily/clean-tmp-residue` on each of
  claude-worker-1..4 — the working artefact.
- `<runtime only>` removal of `/etc/tmpfiles.d/clean-test-residue.conf`
  from claude-worker-1 (only one of the four where it exists).
<!-- codex: Treat tmpfiles cleanup as a cross-VM check even if only claude-worker-1 is expected to have the file. Runtime drift and the checked-in bootstrap block make this a verification item for all four VMs. -->

## Verification

1. **Script syntax**: `sh -n /etc/cron.daily/clean-tmp-residue` exits 0.
2. **Manual dry run**: on `claude-worker-1`, plant a sentinel
   `mkdir -p /tmp/forge-dry-test-sentinel && touch -d '2 days ago'
   /tmp/forge-dry-test-sentinel`, run `sudo /etc/cron.daily/clean-tmp-residue`,
   confirm the dir is gone. Then plant a fresh one with current mtime, run
   the script again, confirm it's preserved (proof the age guard works).
<!-- codex: Add boundary tests for 23h59m kept and 24h+ removed on the actual VM, because `find -mtime +0` behavior is implementation-sensitive. Also test an old parent with a recently modified nested file to expose the parent-mtime in-flight risk. -->
3. **Cron pickup**: `run-parts --test /etc/cron.daily | grep clean-tmp-residue`
   shows the script will run; `systemctl list-timers cron.daily 2>/dev/null
   || systemctl status cron.service` confirms cron is active.
<!-- codex: Debian's default `/etc/cron.daily` path is cron/anacron plus `run-parts`, not a `cron.daily` systemd timer. Verify `cron`/`anacron` packages, `systemctl is-active cron`, and the relevant `/etc/crontab` or `/etc/anacrontab` entry instead of relying on `systemctl list-timers cron.daily`. -->
4. **Cross-VM presence**: on each of `192.168.0.141..144`, the cron file
   exists with the expected content and mode.
<!-- codex: Include owner and checksum/hash verification here, and confirm `run-parts --test` sees the file on each VM. A correct file with the wrong mode, owner, or ignored filename would silently miss the daily run. -->
5. **tmpfiles cleanup**: on `claude-worker-1`, `/etc/tmpfiles.d/clean-test-residue.conf`
   is absent.
6. **Root fs not regressed**: `df -h /` on each VM shows ample free space
   (currently ~17 GB on claude-worker-1; should stay above ~10 GB
   indefinitely with the daily cleaner).
<!-- codex: "Indefinitely" is stronger than the plan proves. Verify post-clean candidate counts/sizes and add a follow-up check after at least one cron cycle to prove the daily schedule actually keeps root below the chosen threshold. -->
7. **Idempotency**: re-running the bootstrap template against an already-fixed
   VM yields no observable changes (mtime + content stable).
<!-- codex: This conflicts with the proposed heredoc write, which will update mtime even when content is unchanged. Either change the implementation to compare before replacing, or weaken this verification to content/mode/owner convergence only. -->

## Out of scope

- **Fixing forge to clean up after itself**: forge's dry-run leaving 396 MB
  scaffolds is the real bug, but it's an upstream concern. The cron script
  is a contention guard, not a root-cause fix.
- **Tightening the global `/tmp` retention from 10d to e.g. 3d**: would
  catch other unknown leaks but risks deleting legitimate scratch dirs the
  user explicitly wants (e.g. `/tmp/rust-repro`). Stay pattern-scoped.
- **Prometheus alert for root fs >85%**: noted as a separate improvement
  worth doing later; not gating this fix. Would have caught the 2026-05-23
  incident at ~26 GB instead of waiting for 31 GB / 100%.
<!-- codex: Alerting is reasonable out of scope, but the mitigation still needs a minimal post-deploy monitoring check because the cleaner can fail silently under the current `2>/dev/null || true` script. -->
- **Moving `/tmp` to `/workspace` or tmpfs**: bigger change with cross-cutting
  side effects (tmpfs caps at RAM size; bind-mount changes `/tmp` semantics
  across reboots). Deferred unless leaks recur after this fix.

<!-- codex-review-status: complete -->
