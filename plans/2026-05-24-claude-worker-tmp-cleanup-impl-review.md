# Implementation review — claude-worker-tmp-cleanup — round 1

<!-- codex-impl-review-status: pending -->

## Summary

The implementation covers all four layers and idempotent writes, but has three important reliability gaps: (1) error suppression on timer enable hides failures, (2) swap recovery is incomplete if bootstrap crashes mid-operation, and (3) `/workspace` presence is assumed rather than verified, risking root-backed fallback. Nit: daemon-reload should be unconditional to match the plan's explicit sequencing.

## Findings

### Timer enable errors silently suppressed
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:166  
**Severity:** important  
<!-- codex: `systemctl enable --now systemd-tmpfiles-clean.timer >/dev/null 2>&1 || true` suppresses all failures, so timer misconfiguration/permission/unit errors are silently ignored and bootstrap can report success while Layer 2 is broken. Remove `|| true` (and ideally keep stderr visible) so failures are surfaced. -->

### Swap recovery incomplete on mid-operation bootstrap crash
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:193-203  
**Severity:** important  
<!-- codex: The first-time swap is not fully crash-safe/idempotent: if a prior run dies after `mv /tmp /tmp.preswap`, reruns skip the recovery branch (`[ ! -d /tmp.preswap ]`) and may attempt mount with a missing/incorrect `/tmp` mountpoint. Add explicit recovery logic when `/tmp.preswap` exists (recreate `/tmp` with 1777, verify mount, and optionally reclaim stale `/tmp.preswap` when safe). -->

### Unverified /workspace mount assumption
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:185-203  
**Severity:** important  
<!-- codex: The code assumes `/workspace` is mounted but does not enforce/verify it before creating `/workspace/.tmp`; if `/workspace` is absent, this creates a directory on `/` and can bind-mount root-backed storage to `/tmp`, defeating the capacity/safety design. Gate Layer 3 with `mountpoint -q /workspace` (hard fail if missing) before writing fstab or mounting. -->

### Daemon-reload conditional vs plan's explicit sequencing
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:161-164,189-191  
**Severity:** nit  
<!-- codex: `systemctl daemon-reload` is conditional on file changes, while the plan explicitly called for `daemon-reload + enable --now` as a required step. This usually works, but making `daemon-reload` unconditional after Layer 2/3 writes better matches the plan and removes ambiguity in verification step 2/7. -->

## Diff stat
 .../cloud-init/claude-worker-bootstrap.sh.tftpl    | 121 +++++++++++++++++++--
 1 file changed, 109 insertions(+), 12 deletions(-)
