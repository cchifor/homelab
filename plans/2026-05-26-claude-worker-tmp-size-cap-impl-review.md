# Implementation review — claude-worker-tmp-size-cap — round 1

<!-- codex-impl-review-status: finalized -->

## Findings

### Path activity check uses filesystem-wide `fuser -m`
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:548
**Severity:** blocker
**Resolution:** Confirmed empirically that `fuser -m PATH` returns exit 0 unconditionally regardless of whether any process actually has files open inside PATH — codex's blocker is correct. Replaced the `fuser -m` check in `score()` with a path-scoped walk of `/proc/[PID]/fd/[N]` whose readlinks match either `path` exactly or `path/...`. New `has_open_fd_in()` helper. No external package dependency (vs `lsof`). Verified post-fix: re-ran the 12-sentinel eviction test with a background writer in `evict-test-12`; oldest 5 deleted in mtime order, `evict-test-12` correctly preserved via the open-fd detection.

### Migration drain does not enforce stop failures
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:372-376
**Severity:** important
**Resolution:** Removed `|| true` from `systemctl stop ttyd.service` and `systemctl stop restic-backup.service` in the legacy-bind migration block. Operator-visible failures from those stops now propagate (the migration block only runs on existing VMs where ttyd/restic-backup definitely exist, so the legitimate-idempotency justification doesn't apply). Kept `|| true` on `tmux kill-server` (returns non-zero when no server is running — re-entry case) and on `fuser -mk` (returns non-zero when nothing to kill). Added a comment block explaining the distinction.

### Open-deleted handling is under-implemented vs plan
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:592
**Severity:** nit
**Resolution:** Added `pids_open_in()` helper that walks `/proc/[PID]/fd/[N]` and collects unique PIDs whose readlinks point inside `path`. Called BEFORE `rm -rf` (because post-delete the readlinks become `<path> (deleted)` and won't match the pattern). Appended `active_pids=...` to the "did not drop" log line so an operator inspecting `journalctl -u tmp-evict.service` after a pressure event can see exactly which PIDs are holding the deleted-but-open space.

## Diff stat
```text
 .../cloud-init/claude-worker-bootstrap.sh.tftpl    | 503 +++++++++++++++------
 platform/incus.tf                                  |  12 +-
 2 files changed, 384 insertions(+), 131 deletions(-)
```
