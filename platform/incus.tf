# =============================================================================
# Incus-hosted claude-worker VMs (rdxa1..rdxa4 each host one VM)
#
# Each rdxa host runs k3s-agent + Incus side-by-side. claude-workerN is a VM
# managed by Incus, pinned to rdxaN via the `target` attribute. The VM gets a
# 32GiB root and a 48GiB custom block volume mounted at /workspace by the
# bootstrap script that runs after first boot.
#
# Naming convention:
#   - Host:                 rdxaN
#   - Incus instance:       claude-worker-N
#   - Incus data volume:    claude-worker-N-data
#   - VM LAN IP:            192.168.0.14N (set via cloud-init.network-config)
#
# The Incus cluster was rebuilt on 2026-05-19 (see platform/README.md §
# "Rebuilding the Incus cluster"). These resources were imported into state
# afterwards via the `terraform import` commands in that section.
#
# The default profile already provides the eth0 macvlan NIC + root disk; this
# file only declares per-instance config: limits, custom data device, and the
# cloud-init blocks. To rotate the SSH key, edit
# var.incus_claude_worker_ssh_pubkey and `tofu apply` — no recreate needed.
# =============================================================================

locals {
  # rdxaN host name from the workers map; assumes 4 workers in the cluster.
  # If the cluster grows beyond 4, add a "claude_worker" flag to var.workers
  # so we can filter by capability instead of relying on the rdxa* naming.
  claude_worker_hosts = {
    for k, w in var.workers : k => w
    if startswith(k, "rdxa")
  }

  # claude-worker-N → rdxaN  (N = the trailing digit on rdxaN)
  claude_workers = {
    for k, w in local.claude_worker_hosts : "claude-worker-${trimprefix(k, "rdxa")}" => {
      target       = k
      vm_ip        = "192.168.0.14${trimprefix(k, "rdxa")}"
      data_volume  = "claude-worker-${trimprefix(k, "rdxa")}-data"
      host_address = w.address
    }
  }
}

# -----------------------------------------------------------------------------
# Per-VM data volume (48 GiB block, mounted at /workspace by bootstrap)
# -----------------------------------------------------------------------------
resource "incus_storage_volume" "claude_worker_data" {
  for_each = local.claude_workers

  name         = each.value.data_volume
  pool         = var.incus_target_pool
  content_type = "block"
  target       = each.value.target

  config = {
    size = var.incus_claude_worker_data_size
  }

  # project + remote are populated by terraform import from the live volume
  # but the resource block doesn't declare them (defaults are used at create
  # time). Without ignore_changes terraform would diff them to null and force
  # a destroy/replace, wiping /workspace data.
  lifecycle {
    ignore_changes = [project, remote]
  }
}

# -----------------------------------------------------------------------------
# VM instances (one per rdxa host)
# -----------------------------------------------------------------------------
resource "incus_instance" "claude_worker" {
  for_each = local.claude_workers

  name     = each.key
  type     = "virtual-machine"
  image    = var.incus_claude_worker_image
  target   = each.value.target
  profiles = ["default"]

  # VM resource limits — shared CPU + ballooned memory so the host can reclaim
  # under pressure. See project memory for the 2026-05-19 OOM incident: doing
  # two heavy in-VM bootstraps in parallel pushed two rdxa hosts past their
  # safety margin and killed sshd on each.
  config = {
    "boot.autostart"            = "true"
    "limits.cpu"                = var.incus_claude_worker_cpu_limit
    "limits.memory"             = var.incus_claude_worker_memory_limit
    "cloud-init.user-data"      = <<-EOT
      #cloud-config
      hostname: ${each.key}
      manage_etc_hosts: true
      fqdn: ${each.key}.lan
      users:
        - name: c4
          groups: [sudo]
          sudo: ALL=(ALL) NOPASSWD:ALL
          shell: /bin/bash
          ssh_authorized_keys:
            - ${var.incus_claude_worker_ssh_pubkey}
      # openssh-server is missing from images:debian/12/cloud arm64. List it
      # explicitly so SSH ends up on disk even if package_update fails on
      # early-boot DNS.
      package_update: true
      packages:
        - openssh-server
        - qemu-guest-agent
      runcmd:
        - systemctl enable --now ssh
        - systemctl enable --now qemu-guest-agent
    EOT
    "cloud-init.network-config" = <<-EOT
      version: 2
      ethernets:
        primary:
          match:
            driver: virtio_net
          set-name: enp5s0
          dhcp4: false
          addresses:
            - ${each.value.vm_ip}/23
          gateway4: 192.168.0.1
          nameservers:
            addresses:
              - 1.1.1.1
              - 192.168.0.1
    EOT
  }

  # Root disk size override at the instance level (default profile defines the
  # root device's pool but lets us size per-instance).
  device {
    name = "root"
    type = "disk"
    properties = {
      pool = var.incus_target_pool
      path = "/"
      size = var.incus_claude_worker_root_size
    }
  }

  # Custom data block volume (separate from root). The bootstrap script formats
  # /dev/sdb as ext4 and mounts it at /workspace.
  device {
    name = "data"
    type = "disk"
    properties = {
      pool   = var.incus_target_pool
      source = each.value.data_volume
    }
  }

  depends_on = [incus_storage_volume.claude_worker_data]

  # image is a launch-time argument for incus_instance; after the VM exists
  # the attribute is null in state but the resource block still references it.
  # project + remote are similarly populated by import and would diff to null
  # without explicit declaration. Without ignore_changes terraform would force
  # a destroy/replace on every plan, destroying the running VM.
  lifecycle {
    ignore_changes = [image, project, remote]
  }
}

# -----------------------------------------------------------------------------
# Run the claude-worker bootstrap after each VM is up. Idempotent — every step
# in the script checks before acting. SSH'd directly to the VM, not via Incus.
#
# Re-runs only when the rendered script content changes (e.g. you edit the
# template, or the ssh_user variable changes).
# -----------------------------------------------------------------------------
resource "null_resource" "claude_worker_incus_bootstrap" {
  for_each = local.claude_workers

  depends_on = [incus_instance.claude_worker]

  triggers = {
    # vm_mac instead of .id: the lxc/incus provider (terraform-plugin-framework
    # based) doesn't expose .id. mac_address is computed-once at instance launch
    # (from volatile.eth0.hwaddr), so destroying + recreating the VM picks a
    # new MAC and re-triggers the bootstrap.
    vm_mac = incus_instance.claude_worker[each.key].mac_address
    # Re-run when the bootstrap template changes. The actual rendered content
    # is the source of truth so any edit to the .tftpl triggers a re-apply.
    script_sha = sha256(templatefile("${path.module}/files/cloud-init/claude-worker-bootstrap.sh.tftpl", {
      ssh_user        = "c4"
      cf_tunnel_token = var.claude_worker_cf_tunnel_token
      restic_repo_url = var.claude_worker_restic_repo_url
      restic_password = var.claude_worker_restic_password
      c4_password     = var.claude_worker_c4_password
    }))
  }

  connection {
    type        = "ssh"
    host        = each.value.vm_ip
    user        = "c4"
    private_key = file(pathexpand("~/.ssh/id_ed25519"))
    timeout     = "5m"
  }

  provisioner "file" {
    content = templatefile("${path.module}/files/cloud-init/claude-worker-bootstrap.sh.tftpl", {
      ssh_user        = "c4"
      cf_tunnel_token = var.claude_worker_cf_tunnel_token
      restic_repo_url = var.claude_worker_restic_repo_url
      restic_password = var.claude_worker_restic_password
      c4_password     = var.claude_worker_c4_password
    })
    # Stage to /root rather than /tmp: /tmp on these VMs is a 12 GiB
    # capped loopback (see claude-worker-bootstrap.sh.tftpl § "/tmp hygiene")
    # — a forge-dry burst could fill /tmp and block the bootstrap upload
    # chicken-and-egg.
    destination = "/root/claude-worker-bootstrap.sh"
  }

  provisioner "remote-exec" {
    inline = [
      "chmod +x /root/claude-worker-bootstrap.sh",
      "sudo /root/claude-worker-bootstrap.sh",
      "rm -f /root/claude-worker-bootstrap.sh",
    ]
  }
}

# -----------------------------------------------------------------------------
# Kubeconfig fan-out to the Incus-hosted claude-worker VMs.
#
# The Proxmox claude-worker VM at 192.168.0.190 is handled by
# null_resource.claude_worker_kubeconfigs in main.tf. The Incus VMs at
# 192.168.0.141..144 need the same two kubeconfigs (RO for c4 + claude-agent
# users, RW gated behind sudo). The locals
# claude_worker_ro_kubeconfig / claude_worker_rw_kubeconfig live in main.tf
# and are reused here.
#
# Targets are hardcoded (not derived from local.claude_workers) so this works
# regardless of whether var.workers has been updated to the rdxa* naming
# scheme (the var.workers map still carries stale q6a-* entries as of
# 2026-05-20; the Incus VMs were imported into state directly).
# -----------------------------------------------------------------------------
locals {
  claude_worker_incus_targets = var.claude_worker_enabled ? {
    "claude-worker-1" = "192.168.0.141"
    "claude-worker-2" = "192.168.0.142"
    "claude-worker-3" = "192.168.0.143"
    "claude-worker-4" = "192.168.0.144"
  } : {}
}

resource "null_resource" "claude_worker_incus_kubeconfigs" {
  for_each = local.claude_worker_incus_targets

  depends_on = [
    null_resource.claude_worker_incus_bootstrap,
    data.kubernetes_secret.claude_agent_ro_token,
    data.kubernetes_secret.claude_agent_rw_token,
  ]

  triggers = {
    ro_sha  = sha256(local.claude_worker_ro_kubeconfig)
    rw_sha  = sha256(local.claude_worker_rw_kubeconfig)
    host_ip = each.value
  }

  connection {
    type        = "ssh"
    host        = each.value
    user        = "c4"
    private_key = file(pathexpand("~/.ssh/id_ed25519"))
    timeout     = "5m"
  }

  provisioner "file" {
    content     = local.claude_worker_ro_kubeconfig
    destination = "/tmp/sa-ro.kubeconfig"
  }

  provisioner "file" {
    content     = local.claude_worker_rw_kubeconfig
    destination = "/tmp/sa-rw.kubeconfig"
  }

  provisioner "remote-exec" {
    inline = [
      "sudo install -d -m 0700 -o c4 -g c4 /home/c4/.kube",
      "sudo install -m 0600 -o c4 -g c4 /tmp/sa-ro.kubeconfig /home/c4/.kube/config",
      "sudo install -d -m 0700 -o claude-agent -g claude-agent /home/claude-agent/.kube",
      "sudo install -m 0600 -o claude-agent -g claude-agent /tmp/sa-ro.kubeconfig /home/claude-agent/.kube/config",
      "sudo install -d -m 0700 -o root -g root /etc/claude-agent",
      "sudo install -m 0400 -o root -g root /tmp/sa-rw.kubeconfig /etc/claude-agent/kube-rw-config",
      "rm -f /tmp/sa-ro.kubeconfig /tmp/sa-rw.kubeconfig",
    ]
  }
}
