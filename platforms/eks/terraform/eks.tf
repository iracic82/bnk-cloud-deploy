locals {
  tools = yamldecode(file("${path.module}/../../../releases/tools.yaml"))

  # Runs before nodeadm on every node. Settles at boot what awsbnkctl does with a privileged DaemonSet:
  #  - 2 MiB hugepages for TMM (2048 x 2 MiB = 4 GiB), so kubelet advertises them from its first start
  #  - proxy ARP on by default, so every VPC-CNI veth created later has it (TMM_CALICO_ROUTER=default)
  #  - inotify headroom, and an udev rule that brings ENA links up (attached ENIs come up down)
  node_prep = <<-EOT
    #!/bin/bash
    set -euo pipefail
    cat > /etc/sysctl.d/90-bnk.conf <<'CONF'
    vm.nr_hugepages = 2048
    net.ipv4.conf.default.proxy_arp = 1
    fs.inotify.max_user_watches = 1048576
    fs.inotify.max_user_instances = 8192
    CONF
    sysctl --system >/dev/null
    cat > /etc/udev/rules.d/70-bnk-ena-up.rules <<'RULE'
    ACTION=="add", SUBSYSTEM=="net", DRIVERS=="ena", RUN+="/sbin/ip link set %k up"
    RULE
    udevadm control --reload-rules
    # TMM's Multus leg uses the reference host-device CNI plugin; the EKS AMI ships only what VPC CNI needs.
    if [ ! -x /opt/cni/bin/host-device ]; then
      mkdir -p /opt/cni/bin
      curl -fsSL "https://github.com/containernetworking/plugins/releases/download/${local.tools.cni_plugins}/cni-plugins-linux-amd64-${local.tools.cni_plugins}.tgz" \
        | tar -xz -C /opt/cni/bin ./host-device ./static
    fi
  EOT

  # VPC CNI prefix delegation, set before any node joins: the CNI then never needs device indexes 2/3,
  # which TMM's ENIs use.
  vpc_cni_config = jsonencode({
    env = { ENABLE_PREFIX_DELEGATION = "true", WARM_PREFIX_TARGET = "1", WARM_ENI_TARGET = "0" }
    # NetworkPolicy enforcement (add-on schema key, a string): apps/dynamo fences the KV-event ports
    enableNetworkPolicy = tostring(try(local.c.aws.network_policy, true))
  })

  tmm_group = {
    tmm = {
      name           = "${local.name}-tmm"
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = [local.aws.tmm_node.instance_type]
      subnet_ids     = [module.vpc.private_subnets[0]] # same AZ as the TMM ENIs
      min_size       = 1
      max_size       = 1
      desired_size   = 1
      # root volume: AMI default (20 GiB). disk_size would be ignored (see the gpu group); resizing
      # rolls these nodes, and for the TMM node that means a new ENI attachment (tests/tf-guard.sh).
      iam_role_name                 = "${local.name}-tmm-node"
      iam_role_use_name_prefix      = false
      iam_role_permissions_boundary = var.permissions_boundary_arn # CI's apply role may only create bounded roles
      iam_role_additional_policies  = { tmm_routes = aws_iam_policy.tmm_routes.arn }
      metadata_options              = { http_endpoint = "enabled", http_tokens = "required", http_put_response_hop_limit = 2 }
      labels                        = { "bnk-cloud-deploy/role" = "tmm", "app" = "f5-tmm" }
      cloudinit_pre_nodeadm         = [{ content_type = "text/x-shellscript; charset=\"us-ascii\"", content = local.node_prep }]
    }
  }

  system_group = {
    system = {
      name           = "${local.name}-system"
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = [local.aws.system_nodes.instance_type]
      subnet_ids     = module.vpc.private_subnets
      min_size       = local.aws.system_nodes.count
      max_size       = local.aws.system_nodes.count + 1
      desired_size   = local.aws.system_nodes.count
      # Root volume through the launch template (disk_size would be ignored, see the gpu group). The AMI
      # default of 20 GiB filled with BNK's and Dynamo's images: DiskPressure and an evicted Dynamo
      # frontend on both system nodes (e2e run 8). Changing it rolls these nodes.
      block_device_mappings         = { xvda = { device_name = "/dev/xvda", ebs = { volume_size = try(local.aws.system_nodes.root_volume_gib, 80), volume_type = "gp3", encrypted = true, delete_on_termination = true } } }
      iam_role_name                 = "${local.name}-system-node"
      iam_role_use_name_prefix      = false
      iam_role_permissions_boundary = var.permissions_boundary_arn
      metadata_options              = { http_endpoint = "enabled", http_tokens = "required", http_put_response_hop_limit = 1 }
      labels                        = { "bnk-cloud-deploy/role" = "system" }
      cloudinit_pre_nodeadm         = [{ content_type = "text/x-shellscript; charset=\"us-ascii\"", content = local.node_prep }]
    }
  }

  # Exists only while gpu_nodes.enabled is true: flip it off in git and the group (and its cost) is gone.
  gpu_group = try(local.gpu.enabled, false) ? {
    gpu = {
      name     = "${local.name}-gpu"
      ami_type = "AL2023_x86_64_NVIDIA"
      # Several types: EC2 launches whichever has capacity (g6.xlarge ran out in us-east-1b on
      # 2026-12-28). One AZ, chosen in the cluster file: capacity is per AZ, and the TMM's AZ keeps
      # picker <-> worker traffic in-AZ.
      instance_types = try(local.gpu.instance_types, [local.gpu.instance_type])
      subnet_ids     = [for i, az in local.aws.azs : module.vpc.private_subnets[i] if contains(try(local.gpu.azs, local.aws.azs), az)]
      min_size       = local.gpu.count
      max_size       = local.gpu.count
      desired_size   = local.gpu.count
      # disk_size is ignored with the module's own launch template (its docs: "Only valid when
      # use_custom_launch_template = false"): the root volume is set here. 150 GiB: vLLM image + weights.
      block_device_mappings         = { xvda = { device_name = "/dev/xvda", ebs = { volume_size = 150, volume_type = "gp3", encrypted = true, delete_on_termination = true } } }
      iam_role_name                 = "${local.name}-gpu-node"
      iam_role_use_name_prefix      = false
      iam_role_permissions_boundary = var.permissions_boundary_arn
      metadata_options              = { http_endpoint = "enabled", http_tokens = "required", http_put_response_hop_limit = 1 }
      labels                        = { "bnk-cloud-deploy/role" = "gpu", "nvidia.com/gpu.present" = "true" }
      taints                        = { gpu = { key = "nvidia.com/gpu", value = "present", effect = "NO_SCHEDULE" } }
    }
  } : {}
}

resource "terraform_data" "api_guard" {
  lifecycle {
    precondition {
      condition     = local.api_open_ok
      error_message = "api_allowed_cidrs contains 0.0.0.0/0: set aws.api_public_open_ack: true to accept a world-reachable (IAM-authenticated) API endpoint, or list your runner and admin CIDRs."
    }
  }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.31.0"

  name               = local.name
  kubernetes_version = local.aws.kubernetes_version

  endpoint_public_access       = local.api_public
  endpoint_public_access_cidrs = local.api_public ? local.api_cidrs : null
  endpoint_private_access      = true

  iam_role_name                 = "${local.name}-cluster"
  iam_role_use_name_prefix      = false
  iam_role_permissions_boundary = var.permissions_boundary_arn

  enable_cluster_creator_admin_permissions = true
  access_entries = {
    for i, arn in var.admin_role_arns : "admin-${i}" => {
      principal_arn = arn
      policy_associations = {
        admin = {
          policy_arn   = "arn:${data.aws_partition.p.partition}:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = { type = "cluster" }
        }
      }
    }
  }

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  addons = {
    vpc-cni                = { before_compute = true, configuration_values = local.vpc_cni_config }
    kube-proxy             = { before_compute = true }
    eks-pod-identity-agent = { before_compute = true }
    coredns                = {}
    metrics-server         = {}
    aws-ebs-csi-driver     = { pod_identity_association = [{ role_arn = aws_iam_role.ebs_csi.arn, service_account = "ebs-csi-controller-sa" }] }
  }

  eks_managed_node_groups = merge(local.tmm_group, local.system_group, local.gpu_group)
}
