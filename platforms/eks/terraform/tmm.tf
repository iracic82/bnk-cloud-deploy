# TMM's data-path ENIs. Created here, attached to the single TMM node at the device index BNK expects
# (external = 3 -> ens8, internal = 2 -> ens7). Tagged so VPC CNI leaves them alone and so the
# cne-controller (cloud mode, CLOUD_HOST_DEVICE_TAG=f5-cne-device) finds them.
locals {
  enis = merge(
    { ext = { subnet = aws_subnet.tmm_ext.id, index = 3, ifname = "ens8" } },
    local.dual ? { int = { subnet = aws_subnet.tmm_int[0].id, index = 2, ifname = "ens7" } } : {}
  )
}

resource "aws_network_interface" "tmm" {
  for_each          = local.enis
  subnet_id         = each.value.subnet
  security_groups   = [aws_security_group.tmm_data.id]
  source_dest_check = false # TMM forwards for VIPs and SNAT addresses it does not own as primary
  description       = "${local.name} TMM ${each.key}"
  tags = {
    Name                               = "${local.name}-tmm-${each.key}"
    "f5-cne-device"                    = each.value.ifname
    "node.k8s.amazonaws.com/no_manage" = "true"
  }
  # The IPAM-allocated self IP is added at install time (it is only known then); keep it.
  lifecycle { ignore_changes = [private_ips, private_ip_list, private_ips_count, private_ip_list_enabled] }
}

# The TMM node group has exactly one instance. Read after the group exists; if AWS replaces the node,
# the scheduled drift plan shows a missing attachment and the next apply re-attaches.
# Guarded by tests/tf-guard.sh: a plan that would replace or destroy this attachment fails CI.
data "aws_instances" "tmm" {
  # node group names carry a generated suffix: read the real name from the module, never rebuild it
  instance_tags        = { "eks:nodegroup-name" = split(":", module.eks.eks_managed_node_groups["tmm"].node_group_id)[1] }
  instance_state_names = ["running"]
  # No depends_on here: on a data source it defers the read to apply time whenever anything in the
  # EKS module changes (adding the GPU node group did), the instance id turns unknown, and the
  # attachment below is replaced: TMM's NIC is detached mid-traffic. The node group reference in
  # instance_tags already orders this after the TMM node group, and only that group.
}

resource "aws_network_interface_attachment" "tmm" {
  for_each             = local.enis
  instance_id          = one(data.aws_instances.tmm.ids)
  network_interface_id = aws_network_interface.tmm[each.key].id
  device_index         = each.value.index
}
