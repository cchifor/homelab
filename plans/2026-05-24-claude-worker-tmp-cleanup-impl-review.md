# Implementation review — claude-worker-tmp-cleanup — round 1

<!-- codex-impl-review-status: finalized -->

## Findings

### Timer enable errors silently suppressed
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:166
**Severity:** important
**Resolution:** Fixed in `74736e3`. Removed `>/dev/null 2>&1 || true` from the `systemctl enable --now systemd-tmpfiles-clean.timer` invocation; also moved it to run AFTER the unconditional daemon-reload so the drop-in is loaded before activation.

### Swap recovery incomplete on mid-operation bootstrap crash
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:193-203
**Severity:** important
**Resolution:** Fixed in `74736e3`. Added a recovery branch that detects an existing `/tmp.preswap` (from a prior crashed run), ensures `/tmp` exists with `1777`, and completes the mount instead of skipping the block.

### Unverified /workspace mount assumption
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:185-203
**Severity:** important
**Resolution:** Fixed in `74736e3`. Added `mountpoint -q /workspace || exit 1` as a hard precondition before any Layer-3 work, with a clear error message. Bootstrap refuses to proceed rather than silently set up a root-backed `/tmp` bind.

### Daemon-reload conditional vs plan's explicit sequencing
**Location:** platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl:161-164,189-191
**Severity:** nit
**Resolution:** Fixed in `74736e3`. The two conditional `systemctl daemon-reload` calls (inside cmp-s guards and inside the fstab grep guard) were replaced by a single unconditional reload after Layer 2 + Layer 3 writes. Matches the plan's explicit sequencing.

## Diff stat
 .../cloud-init/claude-worker-bootstrap.sh.tftpl    | 121 +++++++++++++++++++--
 1 file changed, 109 insertions(+), 12 deletions(-)
