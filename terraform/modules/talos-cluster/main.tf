terraform {
  required_providers {
    proxmox = {
      source = "bpg/proxmox"
    }
    talos = {
      source = "siderolabs/talos"
    }
    local = {
      source = "hashicorp/local"
    }
  }
}

locals {
  endpoint = "https://${var.vip}:6443"

  # iac-k8s' talos-logs Service (apps/base/vector/service.yaml): its fixed cluster IP, in the
  # part of the Service range Kubernetes keeps for fixed addresses. Change both together.
  talos_logs_endpoint = "tcp://10.96.0.50:6050/"

  ips = { for name, node in var.nodes : name => split("/", node.ip)[0] }

  # Everything else comes from the name, e.g. prx-002-srv-prod-core-worker-001
  # is a worker on prx-002 in the worker-001 pool.
  hosts = { for name in keys(var.nodes) : name => regex("^(prx-[0-9]+)-", name)[0] }
  roles = { for name in keys(var.nodes) : name => can(regex("-control-[0-9]+$", name)) ? "controlplane" : "worker" }
  pools = { for name in keys(var.nodes) : name => regex("(worker-[0-9]+)$", name)[0] if local.roles[name] == "worker" }

  # The zone is the hypervisor, so pods can be spread across Proxmox nodes with
  # topologySpreadConstraints/podAntiAffinity on topology.kubernetes.io/zone.
  labels = {
    for name, node in var.nodes : name => merge(
      { "topology.kubernetes.io/zone" = local.hosts[name] },
      contains(keys(local.pools), name) ? { "${var.domain}/pool" = local.pools[name] } : {},
      # Used with Longhorn's create-default-disk-labeled-nodes setting.
      node.longhorn_disk != null ? { "node.longhorn.io/create-default-disk" = "true" } : {},
      node.labels,
    )
  }

  control_planes    = sort([for name in keys(var.nodes) : name if local.roles[name] == "controlplane"])
  control_plane_ips = [for name in local.control_planes : local.ips[name]]

  # Without workers everything has to run on the control plane.
  schedule_on_control_planes = length(local.control_planes) == length(var.nodes)
}

# -----------------------------------------------------
# VMs
# -----------------------------------------------------

resource "proxmox_virtual_environment_vm" "node" {
  for_each = var.nodes

  name        = each.key
  node_name   = local.hosts[each.key]
  vm_id       = each.value.vmid
  tags        = ["talos", var.context, local.roles[each.key]]
  description = "Talos ${local.roles[each.key]} for ${var.name}, managed by iac-homelab."

  machine       = "q35"
  scsi_hardware = "virtio-scsi-single"

  on_boot         = true
  stop_on_destroy = true

  agent {
    enabled = true
  }

  cpu {
    cores = each.value.cores
    type  = "host"
  }

  memory {
    dedicated = each.value.memory
  }

  # The installer image from UnattendedInstallConfig expects this to be /dev/sda.
  disk {
    datastore_id = var.vm_datastore
    file_id      = var.image_file_ids[local.hosts[each.key]]
    interface    = "scsi0"
    file_format  = "raw"
    size         = each.value.disk
    iothread     = true
    discard      = "on"
    ssd          = true
  }

  # Longhorn's data disk (/dev/sdb), see the longhorn UserVolumeConfig.
  dynamic "disk" {
    for_each = each.value.longhorn_disk != null ? [each.value.longhorn_disk] : []

    content {
      datastore_id = var.vm_datastore
      interface    = "scsi1"
      file_format  = "raw"
      size         = disk.value
      iothread     = true
      discard      = "on"
      ssd          = true
    }
  }

  network_device {
    bridge  = var.bridge
    model   = "virtio"
    vlan_id = var.vlan_id
  }

  operating_system {
    type = "l26"
  }

  # Read by Talos's nocloud platform for the static IP.
  initialization {
    datastore_id = var.vm_datastore

    ip_config {
      ipv4 {
        address = each.value.ip
        gateway = var.gateway
      }
    }

    dns {
      domain  = var.domain
      servers = var.nameservers
    }
  }

  lifecycle {
    # The image is only used for the first boot, Talos upgrades itself in place.
    ignore_changes = [disk[0].file_id]
  }
}

# -----------------------------------------------------
# Talos
# -----------------------------------------------------

resource "talos_machine_secrets" "this" {
  talos_version = var.talos_contract
}

data "talos_machine_configuration" "node" {
  for_each = var.nodes

  cluster_name       = var.name
  cluster_endpoint   = local.endpoint
  machine_type       = local.roles[each.key]
  machine_secrets    = talos_machine_secrets.this.machine_secrets
  talos_version      = var.talos_contract
  kubernetes_version = var.kubernetes_version

  config_patches = concat(
    [
      yamlencode({
        machine = {
          certSANs = ["${each.key}.${var.domain}", local.ips[each.key]]
        }
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "HostnameConfig"
        auto       = { "$patch" = "delete" }
        hostname   = each.key
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "UnattendedInstallConfig"
        installer = {
          image = var.installer_image
        }
        provisioning = {
          diskSelector = {
            match = "disk.dev_path == \"/dev/sda\""
          }
        }
      }),
      # The node's own address as its Kubernetes InternalIP. Unset, Talos picks one outside the
      # cluster's pod subnets, which can be a CNI's own address (Cilium's cilium_host, from a pod
      # range Talos doesn't know about).
      yamlencode(merge(
        {
          apiVersion = "v1alpha1"
          kind       = "KubeNodeConfig"
          labels     = local.labels[each.key]
          nodeIP     = { validSubnets = ["${local.ips[each.key]}/32"] }
        },
        local.roles[each.key] == "controlplane" && local.schedule_on_control_planes ? {
          taints = { "node-role.kubernetes.io/control-plane" = { "$patch" = "delete" } }
        } : {}
      )),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KubeletConfig"
        config = {
          # The kubelet's serving certificate from the cluster CA (a CSR approved by iac-k8s'
          # kubelet-serving-cert-approver) instead of self-signed, so metrics-server can verify
          # it. Until the CSR is approved the kubelet has no serving certificate (no logs/exec).
          serverTLSBootstrap = true
          # Unused images are removed from 70% disk use down to 60% (the kubelet's defaults are
          # 85 and 80): upgrades leave the old images behind, and cleanup starts well before the
          # kubelet evicts pods at 85% image filesystem use.
          imageGCHighThresholdPercent = 70
          imageGCLowThresholdPercent  = 60
        }
      }),
      # Also set via cloud-init for first boot, this lets nameserver changes apply without a reboot.
      yamlencode({
        apiVersion  = "v1alpha1"
        kind        = "ResolverConfig"
        nameservers = [for address in var.nameservers : { address = address }]
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "LinkAliasConfig"
        name       = "net0"
        selector = {
          match = "link.driver == \"virtio_net\""
        }
      }),
      # Talos' own logs (its services' and the kernel's, as service kernel) to the Vector on the
      # same node, through iac-k8s' talos-logs Service (apps/base/vector/service.yaml), into
      # VictoriaLogs. Until that exists (a rebuild, before Flux), Talos keeps retrying. No
      # KmsgLogConfig: it delivered only a fraction of the kernel's lines that these carry.
      yamlencode({
        machine = {
          logging = {
            destinations = [{
              endpoint = local.talos_logs_endpoint
              format   = "json_lines"
            }]
          }
        }
      }),
    ],
    local.roles[each.key] == "controlplane" ? [
      yamlencode({
        apiVersion    = "v1alpha1"
        kind          = "KubeAPIServerConfig"
        certExtraSANs = concat([var.vip], [for name in local.control_planes : "${name}.${var.domain}"])
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "Layer2VIPConfig"
        name       = var.vip
        link       = "net0"
      }),
      # etcd's peer URL on the node's own address, for the same reason as the kubelet's above:
      # Talos keeps the member's peer URL in line with it while etcd runs. It still listens on
      # every address (listenSubnets unset).
      yamlencode({
        cluster = {
          etcd = {
            advertisedSubnets = ["${local.ips[each.key]}/32"]
          }
        }
      }),
      # Trimmed from Talos' default (Metadata for everything), see the file. A change restarts
      # kube-apiserver on each control plane.
      yamlencode({
        apiVersion    = "v1alpha1"
        kind          = "KubeAuditPolicyConfig"
        configuration = yamldecode(file("${path.module}/audit-policy.yaml"))
      }),
      # No Flannel or kube-proxy: iac-k8s' Cilium is the network and handles Services, so a new
      # cluster's nodes stay NotReady until Cilium is installed (iac-k8s' docs/rebuild.md).
      # Control planes only, they deploy Talos' manifests (Talos refuses KubeProxyConfig on
      # workers). Talos doesn't delete what it deployed before: `talosctl upgrade-k8s --to <the
      # current version>` prunes it.
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KubeFlannelCNIConfig"
        "$patch"   = "delete"
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KubeProxyConfig"
        enabled    = false
      }),
    ] : [],
    # etcd's metrics on their own plain HTTP port (2381); the client port
    # still requires a client certificate.
    local.roles[each.key] == "controlplane" && each.value.etcd_metrics ? [
      yamlencode({
        cluster = {
          etcd = {
            extraArgs = {
              "listen-metrics-urls" = "http://0.0.0.0:2381"
            }
          }
        }
      }),
    ] : [],
    # Keeps Longhorn's replicas off the system disk, so a full volume can't cause evictions.
    # User volumes are mounted under /var/mnt, which the kubelet already has, so it needs
    # no extraMounts (they can't be set anyway, .machine.kubelet conflicts with KubeletConfig).
    each.value.longhorn_disk != null ? [
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "UserVolumeConfig"
        name       = "longhorn"
        provisioning = {
          diskSelector = {
            match = "disk.dev_path == \"/dev/sdb\""
          }
          minSize = "1GiB"
          grow    = true
        }
      }),
    ] : []
  )
}

# Only used to drain nodes during OS upgrades.
ephemeral "talos_cluster_kubeconfig" "this" {
  machine_secrets = talos_machine_secrets.this.machine_secrets
  cluster_name    = var.name
  endpoint        = local.endpoint
}

# Applies the config (installing from maintenance mode on first boot) and upgrades
# the OS when installer_image changes. Use -parallelism=1 so nodes upgrade one at a time.
resource "talos_machine" "node" {
  for_each = var.nodes

  node                  = local.ips[each.key]
  client_configuration  = talos_machine_secrets.this.client_configuration
  machine_configuration = data.talos_machine_configuration.node[each.key].machine_configuration
  image                 = var.installer_image

  # Nowhere to drain to with a single node.
  drain_on_upgrade = length(var.nodes) > 1
  kubeconfig_wo    = length(var.nodes) > 1 ? ephemeral.talos_cluster_kubeconfig.this.kubeconfig_raw : null

  # Kubernetes upgrades are owned by talos_cluster.
  ignore_kubernetes_upgrade_drift = true

  depends_on = [proxmox_virtual_environment_vm.node]
}

# Bootstraps etcd and upgrades Kubernetes when kubernetes_version changes.
resource "talos_cluster" "this" {
  node                 = local.control_plane_ips[0]
  control_plane_nodes  = local.control_plane_ips
  client_configuration = talos_machine_secrets.this.client_configuration
  kubernetes_version   = var.kubernetes_version

  depends_on = [talos_machine.node]
}

data "talos_client_configuration" "this" {
  cluster_name         = var.name
  client_configuration = talos_machine_secrets.this.client_configuration
  endpoints            = local.control_plane_ips
  nodes                = [for name in sort(keys(var.nodes)) : local.ips[name]]
}

# The talosconfig was a file written by Terraform. It's an output now (build.sh writes the file),
# so the state doesn't depend on the machine that applied it (CI and workstations). Forgotten, not
# deleted: the file stays where it is.
removed {
  from = local_sensitive_file.talosconfig

  lifecycle {
    destroy = false
  }
}
