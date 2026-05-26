# Implementation review — claude-worker-tmp-size-cap — round 1

<!-- codex-impl-review-status: pending -->

## Summary
- The core direction matches the plan (loopback-capped `/tmp`, post-`/workspace` ordering, restic exclude, `/root` bootstrap staging), and runtime validation is strong.
- Biggest correctness issue: eviction “active writer” detection uses `fuser -m`, which checks the whole filesystem, not just the candidate path; this can mis-rank or effectively neutralize LRU behavior.
- Migration safety is weaker than planned: service drain steps are best-effort (`|| true`) instead of enforced stop-with-timeout, so the tmux/socket orphan class can regress under stubborn holders.
- Open-deleted handling is only partial versus plan (no PID logging, no bounded retry semantics), reducing operator diagnosability during pressure events.
- No obvious secrets/authz regressions in the diff; primary risks are operational correctness and drift from planned safeguards.

## Findings

### Path activity check uses filesystem-wide `fuser -m`
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:548  
**Severity:** blocker  
<!-- codex: `fuser -m -- "$path"` matches processes using the same mounted filesystem, not just that candidate path, so a single unrelated /tmp user can mark many/all candidates as “active now.” This breaks intended LRU ordering and can prevent expected eviction behavior; switch to a path-scoped check (e.g., `fuser "$path"` / `lsof +D` with bounded cost) and keep recursive mtime as fallback. -->

### Migration drain does not enforce stop failures
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:372, platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:373, platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:374, platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:376  
**Severity:** important  
<!-- codex: The plan required hard-stop behavior if `ttyd`/related holders would not stop promptly, but implementation uses `|| true` and proceeds. That can reintroduce busy-/tmp and session-orphan failure modes during migration; enforce explicit timeout-and-fail on critical drains before unmount. -->

### Open-deleted handling is under-implemented vs plan
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:592  
**Severity:** nit  
<!-- codex: Plan called for logging open PID details and bounded retry/skip semantics when `df` does not drop after deletion; code only emits a generic note. Add PID capture (`fuser`/`lsof` output) and explicit bounded handling to improve observability and make behavior match design intent. -->

## Diff stat
```text
 .../cloud-init/claude-worker-bootstrap.sh.tftpl    | 503 +++++++++++++++------
 platform/incus.tf                                  |  12 +-
 2 files changed, 384 insertions(+), 131 deletions(-)
```