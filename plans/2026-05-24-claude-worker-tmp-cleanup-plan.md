# claude-worker /tmp cleanup — generic /tmp hygiene, not per-tool patches

## Codex Review

- The plan has the right system-layer direction, but the generic 12 h `/tmp` aging is too broad without explicit exclusions for active IPC/runtime paths such as `tmux-*`, `ssh-*`, `.X11-unix`, and `systemd-private-*`.
- The live bind-mount migration has a correctness bug: old root-fs `/tmp` contents become hidden after the bind and will not be cleaned by tmpfiles, so root space may remain consumed.
- The Prometheus coverage claim is not supported by the repo: node-exporter appears to cover the rdxa k3s hosts, while Incus VM disk metrics for `192.168.0.141..144` need an explicit scrape/exporter path.
- `/workspace` is already shared with Docker/containerd and agent data, so moving `/tmp` there trades root exhaustion for workspace exhaustion unless the rollout reserves capacity and verifies mount options.
- Verification needs to be tightened for Debian 12/systemd 252 behavior, full tmpfiles config loading, reboot persistence, Helm rendering, and alert rows for the actual VM filesystems.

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
With a 31 GB root fs, no retention strategy that lets `/tmp` content
live for ≥1 day on root can survive a moderate burst. Two design knobs:

- **Where `/tmp` lives.** On the 31 GB root, every leaky day risks fill.
  On `/workspace` (47 GB), the same leak buys ~1 extra day. Neither is
  unbounded.
- **How aggressive retention is.** `12 h` retention + `hourly` cleanup
  bounds peak residue at ~26 GB (the maximum 12-h burst) plus the
  in-flight hour. Tightening to `6 h` halves that. `24 h` is too lax
  for this workload.

<!-- codex: This capacity math treats `/workspace` as mostly available, but the bootstrap already relocates Docker and containerd there. Add a reserve calculation for Docker/containerd/agent data or the plan can simply move the outage mode from root-full to workspace-full. -->

This plan uses **`/tmp` on `/workspace` + `12 h` retention + hourly
cleanup tick**, with monitoring as the safety net. If the burst rate
ever exceeds ~24 GB/h sustained, no system-layer change saves us — that
becomes a forge-side problem with monitoring catching it before
catastrophic failure.

## Approach — five-layer defense, all standard mechanisms

### Layer 1 — Aggressive `/tmp` aging via standard `systemd-tmpfiles`

Replace the broken `clean-test-residue.conf` with a single generic rule
that ages out **everything** in `/tmp` not modified in the last 12 hours:

```
# /etc/tmpfiles.d/00-tmp-retention.conf
#
# Override Debian's default no-age /tmp policy. Anything in /tmp not
# modified in 12 h is fair game for systemd-tmpfiles-clean. Pattern-
# agnostic — catches all current and future leaky scratch dirs without
# enumerating tool names.
#
# /var/tmp retains the system default (30 d) elsewhere; this rule is
# /tmp-only.
d /tmp 1777 root root 12h
```

The `d` type with `12h` age tells `systemd-tmpfiles --clean` to:
- Walk `/tmp` recursively.
- Delete any file/dir with mtime older than 12 h.
- Remove empty parent dirs in `/tmp` afterward (this is what eventually
  reaps `forge-dry-XXX/` once its contents are aged out).
- Preserve `/tmp` itself.

<!-- codex: A generic 12 h sweep can remove active-but-old IPC/runtime paths such as `/tmp/tmux-*`, `/tmp/ssh-*`, `.X11-unix`, and `systemd-private-*`; the old rule explicitly avoided some of these. Add system/runtime exclusions before claiming no service disruption, especially because tmux sockets are central to these workers. -->

This is the canonical Linux mechanism. No custom script. No per-tool
patterns.

### Layer 2 — Hourly cleanup tick (override the daily default)

`systemd-tmpfiles-clean.timer` runs daily by default (~17 min after the
machine has been up >15 min, then every 24 h). That's too slow given
our capacity math. Override with a drop-in:

```
# /etc/systemd/system/systemd-tmpfiles-clean.timer.d/hourly.conf
[Timer]
# Reset upstream's daily OnBootSec / OnUnitActiveSec and switch to a
# wall-clock hourly cadence. Layer-1's 12 h retention plus this hourly
# tick bounds peak /tmp residue at ~12 h of bursts (~24 GB at the
# observed 2 GB/h average, more during peaks).
OnBootSec=
OnUnitActiveSec=
OnCalendar=hourly
```

`systemctl daemon-reload && systemctl restart systemd-tmpfiles-clean.timer`
to pick up the new cadence.

### Layer 3 — Move `/tmp` to `/workspace/.tmp`

Bind-mount `/tmp` onto `/workspace/.tmp` so `/tmp` pressure no longer
threatens the 31 GB root fs. `/workspace` is the 47 GB block volume
already mounted on each VM (and already used for `/var/lib/docker` +
`/var/lib/containerd` bind-mounts — same pattern).

Two operational choices:

- **Persistence across reboots**: bind-mounting to disk keeps content
  across reboot. Standard tmpfs `/tmp` (Fedora-style) doesn't. For these
  cattle-VMs the distinction is mostly moot — Layer 1+2 wipe stale
  content quickly anyway.
- **No RAM tax**: tmpfs would compete with the VM's 6 GiB RAM cap.
  Disk-backed `/tmp` avoids that entirely; relevant given the observed
  396 MB/run scaffold size.

Wire it via `/etc/fstab`:

```
/workspace/.tmp  /tmp  none  bind,nofail,x-systemd.requires=/workspace  0  0
```

<!-- codex: This is a world-writable persistent scratch mount, so add and verify at least `nodev,nosuid` unless there is a concrete compatibility reason not to. Also verify the systemd ordering actually produces the desired `After=/Requires=` behavior on reboot, not only during the first live mount. -->

- `nofail` so a missing `/workspace` doesn't drop the boot into
  emergency mode.
- `x-systemd.requires=/workspace` ensures `/workspace` is mounted first
  (avoids a race where `/tmp` binds onto an empty `/workspace`
  mountpoint).
- The bootstrap creates `/workspace/.tmp 1777 root:root` before adding
  the fstab line and does the first `mount /tmp` itself; subsequent
  boots pick it up via fstab.

**Migration risk**: if anything has open file handles in `/tmp` when
the bind activates, those handles point at the old (root-fs) inodes.
First-run on a live VM needs a brief drain (described in §
"One-shot apply"); fresh boots are unaffected.

### Layer 4 — User-editable exclusions for opt-in long-lived scratch

12 h retention will sweep things like `/tmp/rust-repro`,
`/tmp/mutmut-pr-gate`, etc. that the user is actively using as
multi-day scratch dirs. systemd-tmpfiles has a first-class mechanism
for this: the `x` rule type (ignore path).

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

The bootstrap writes this file ONCE (only if absent) so operator edits
survive subsequent bootstrap re-runs.

### Layer 5 — Prometheus disk-pressure alert (defense in depth)

If any of layers 1-4 fail (cleaner timer disabled, mount unit fails,
burst rate exceeds design envelope), we want to find out before 100 %.
Add a `PrometheusRule` against the existing kube-prometheus-stack:

```yaml
# Snippet for apps/charts/kube-prometheus-stack-values/values.yaml
# (additionalPrometheusRulesMap section)
node-disk-pressure:
  groups:
    - name: node-disk-pressure
      rules:
        - alert: NodeFilesystem80
          expr: |
            100 * (1 -
              node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs|nsfs"}
              /
              node_filesystem_size_bytes{fstype!~"tmpfs|overlay|squashfs|nsfs"}
            ) > 80
          for: 15m
          labels: { severity: warning }
          annotations:
            summary: "{{ $labels.instance }}: {{ $labels.mountpoint }} > 80% full"
```

Catches both root and `/workspace` for every node node-exporter sees,
including the rdxa hosts AND the claude-worker VMs (per the recent
"rdxa hosts" Incus-Fleet panel work). 15 m smoothing avoids paging on
brief I/O spikes.

<!-- codex: The repo evidence only shows node-exporter coverage for the rdxa k3s hosts and Incus metrics scraping on `:8443`; it does not show node-exporter targets for the claude-worker VMs at `192.168.0.141..144`. Either install/scrape node-exporter in the VMs or make VM-local disk checks explicit, otherwise Layer 5 misses the failure this plan is meant to catch. -->

## One-shot apply across the four VMs (live migration)

After the bootstrap-template change is committed, do NOT trigger a full
`tofu apply` (disruptive — see Heads-up below). Per-VM, in this order:

1. **Pre-flight**: confirm `/workspace` has free space comparable to
   current `/tmp` usage (`du -sh /tmp` vs `df /workspace`).
2. **Stage**: `mkdir -p /workspace/.tmp && chmod 1777 /workspace/.tmp`.
3. **Drain**: `lsof /tmp 2>/dev/null | tail -n +2` — if anything has
   open handles, brief operator notice (or `sudo lsof -t /tmp | xargs
   kill -HUP` if reckless; this plan does NOT do that automatically).
4. **Migrate**: `cp -a /tmp/. /workspace/.tmp/` to preserve existing
   contents the user might want, then add the fstab line, then
   `mount /tmp` (the bind activates). Old root-fs `/tmp` content is now
   shadowed; deleting it requires unbinding first or it'd delete from
   `/workspace/.tmp` instead. Leave it shadowed; standard cleanup will
   eventually clear it via Layer 1+2 once bound, or operator can
   `umount /tmp && rm -rf /tmp/*` once they're confident.
5. **Install Layer 1**: write `/etc/tmpfiles.d/00-tmp-retention.conf`,
   delete the stale `clean-test-residue.conf`.
6. **Install Layer 2**: drop the timer override + `systemctl
   daemon-reload + systemctl restart systemd-tmpfiles-clean.timer`.
7. **Install Layer 4**: write the empty `zz-tmp-keep.conf` template.
8. **Sanity sweep**: `systemd-tmpfiles --clean /etc/tmpfiles.d/00-tmp-retention.conf`
   manually once; observe what it deletes.
9. **Layer 5**: apply the `PrometheusRule` via kustomize/helm (same
   path as the rdxa-fleet dashboard work). One commit; cluster-wide.

<!-- codex: The shadowed root-fs `/tmp` contents will not be cleaned by tmpfiles once `/tmp` is bound to `/workspace/.tmp`; they remain charged to `/` until explicitly cleaned before the bind or via a careful unbind-and-delete step. `lsof` is not installed by the current bootstrap, `lsof /tmp` is not a recursive open-file audit, and `cp -a /tmp/.` can fail on sockets/FIFOs under `set -e`. -->

Total <2 min per VM; no service disruption.

## Heads-up — `script_sha` trigger consequence

Editing the bootstrap template changes the SHA Terraform uses in
`null_resource.claude_worker_incus_bootstrap`'s trigger. The next
**non-targeted** `tofu plan/apply` will plan a replacement for all four
`claude_worker_incus_bootstrap[*]` resources → re-runs bootstrap →
rebuilds each VM's tmux session (~16 s per VM observed on 2026-05-22).

Bootstrap is idempotent; this just means open tmux work is lost across
the apply. Same trade-off accepted on 2026-05-22.

## Critical files

- `platform/files/cloud-init/claude-worker-bootstrap.sh.tftpl` — REPLACE
  the existing bad `clean-test-residue.conf` write block at line 101
  with:
  1. `install`-from-content writes for the three new config files
     (`00-tmp-retention.conf`, `zz-tmp-keep.conf` if absent, timer
     drop-in).
  2. `rm -f /etc/tmpfiles.d/clean-test-residue.conf`.
  3. fstab line for `/tmp` bind + first-time mount.
  4. `systemctl daemon-reload` + timer restart.
  Mirrors existing idempotent-write patterns (`cmp -s` + `install`).
- `apps/charts/kube-prometheus-stack-values/values.yaml` — add the
  `additionalPrometheusRulesMap.node-disk-pressure` block.
- `<runtime only>` per-VM `/etc/tmpfiles.d/00-tmp-retention.conf`,
  `/etc/tmpfiles.d/zz-tmp-keep.conf`,
  `/etc/systemd/system/systemd-tmpfiles-clean.timer.d/hourly.conf`,
  `/etc/fstab` line for `/tmp`, removal of
  `/etc/tmpfiles.d/clean-test-residue.conf`.

## Verification

1. **Tmpfiles syntax**:
   `systemd-tmpfiles --create --dry-run /etc/tmpfiles.d/00-tmp-retention.conf`
   exits 0.
2. **Timer cadence**: `systemctl list-timers
   systemd-tmpfiles-clean.timer` shows `OnCalendar=hourly` with next
   trigger within the next hour. `systemctl status` confirms the
   drop-in is loaded.
3. **Boundary aging tests** on `claude-worker-1`:
   - Sentinel A — DELETED (>12 h old):
     `mkdir /tmp/sentinel-old && touch -d '13 hours ago' /tmp/sentinel-old`.
   - Sentinel B — KEPT (<12 h old):
     `mkdir /tmp/sentinel-young`.
   - Sentinel C — KEPT via exclude (>12 h old, but excluded):
     `mkdir /tmp/sentinel-keep && touch -d '24 hours ago'
     /tmp/sentinel-keep`, then add `x /tmp/sentinel-keep` to
     `/etc/tmpfiles.d/zz-tmp-keep.conf`.
   - Run `sudo systemd-tmpfiles --clean`.
   - Expect: A deleted, B kept, C kept. Demonstrates Layer 1 + 4 work
     end-to-end.
4. **`/tmp` is on `/workspace`** on each VM:
   `findmnt /tmp` shows `/workspace/.tmp` as the source. `df /tmp`
   shows the 47 GB block device, not the 31 GB root.
5. **Cross-VM presence** on `192.168.0.141..144`:
   - All four conf files exist with correct mode/owner; sha256 of the
     two repo-managed files (`00-tmp-retention.conf`, timer drop-in)
     matches canonical.
   - `clean-test-residue.conf` is absent.
   - `findmnt /tmp` shows `/workspace/.tmp` on each.
6. **Prometheus alert**: `kubectl -n monitoring get prometheusrule |
   grep node-disk-pressure` shows the rule loaded. `kubectl -n
   monitoring exec prometheus-... -- promtool query instant '<expr>'`
   returns rows for each node + filesystem, confirming the expression
   evaluates.
7. **Post-deploy disk check (T+24 h)**: `df -h /` and `df -h /workspace`
   on all four VMs are well under 80 %. If any crossed 80 % despite
   layers 1-4, Layer 5 should have fired — confirm the alert is in
   `pending` or `firing` state.
8. **Idempotency**: re-running the bootstrap template against a fixed
   VM yields no observable changes in the new config files' content,
   mode, or owner. `cmp -s` guard skips redundant writes so mtime is
   stable in practice.

<!-- codex: Debian 12/systemd 252 may not support the proposed `systemd-tmpfiles --dry-run`, and the one-shot sanity sweep passes only `00-tmp-retention.conf`, bypassing `zz-tmp-keep.conf` exclusions. Add `systemd-tmpfiles --cat-config`/real sentinel tests, `findmnt -no OPTIONS /tmp`, a reboot persistence check, `helm template`/PrometheusRule validation, and explicit alert query rows for `192.168.0.141..144`. -->

## Out of scope

- **Fixing forge to clean up its dry-runs**: upstream concern. This
  plan contains damage at the system layer; the application-layer bug
  remains.
- **Switching `/tmp` to tmpfs (Fedora-style)**: would tie `/tmp` size
  to RAM (6 GiB per VM, minus k8s + Incus + agents ≈ 2-3 GiB
  available). Too tight for the observed 396 MB/run scaffolds running
  in parallel. Disk-backed `/tmp` on `/workspace` gives 47 GB headroom
  for no RAM cost.
- **Per-user `$TMPDIR`**: would isolate tools to a user-scoped scratch
  area, but requires application/agent cooperation (set `TMPDIR`
  before invoking forge etc.). Worth considering as a separate
  initiative; doesn't replace Layer 1.
- **Tightening `/var/tmp` from the 30 d default**: `/var/tmp` is
  designed for longer-lived scratch (survives reboot). Leave at
  upstream defaults.

<!-- codex-review-status: complete -->