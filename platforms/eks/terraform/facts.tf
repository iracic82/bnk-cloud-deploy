# Everything the cluster-side install needs that only exists once AWS has built it. The installer
# reads this one parameter, so the pipeline, Argo CD and a workstation all install from the same facts.
resource "aws_ssm_parameter" "facts" {
  name = "/bnk-cloud-deploy/${local.name}/facts"
  type = "String"
  value = jsonencode({
    cluster      = local.name
    region       = local.aws.region
    account      = data.aws_caller_identity.me.account_id
    vpc_id       = module.vpc.vpc_id
    vpc_cidr     = local.aws.vpc_cidr
    service_cidr = module.eks.cluster_service_cidr
    az           = local.az0
    subnets = merge(
      { mgmt = { id = module.vpc.private_subnets[0], cidr = module.vpc.private_subnets_cidr_blocks[0] } },
      { ext = { id = aws_subnet.tmm_ext.id, cidr = local.ext_cidr } },
      local.dual ? { int = { id = aws_subnet.tmm_int[0].id, cidr = local.int_cidr } } : {}
    )
    enis = { for k, e in aws_network_interface.tmm : k => {
      id = e.id, mac = e.mac_address, device_index = local.enis[k].index, ifname_hint = local.enis[k].ifname
    } }
    tmm_instance_id     = one(data.aws_instances.tmm.ids)
    controller_role_arn = aws_iam_role.cne_controller.arn
    installer_role_arn  = aws_iam_role.installer.arn
    traces_bucket       = local.obs_bundled ? aws_s3_bucket.traces[0].bucket : ""
  })
}
