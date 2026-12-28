locals {
  oidc_host = replace(module.eks.cluster_oidc_issuer_url, "https://", "")
  irsa_trust = {
    for k, sa in {
      controller = "system:serviceaccount:f5-cne-system:f5-cne-controller"
      installer  = "system:serviceaccount:bnk-system:bnk-installer"
      } : k => jsonencode({
        Version = "2012-10-17"
        Statement = [{
          Effect    = "Allow"
          Principal = { Federated = module.eks.oidc_provider_arn }
          Action    = "sts:AssumeRoleWithWebIdentity"
          Condition = { StringEquals = { "${local.oidc_host}:sub" = sa, "${local.oidc_host}:aud" = "sts.amazonaws.com" } }
        }]
    })
  }
}

# BNK cne-controller, AWS cloud mode: discovers the VPC and puts Gateway VIPs on TMM's ENI.
# IRSA, not Pod Identity: the controller looks for the IRSA env (AWS_ROLE_ARN + web identity token).
resource "aws_iam_role" "cne_controller" {
  name                 = "${local.name}-cne-controller"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy   = local.irsa_trust.controller
}

locals {
  own_tag = { "aws:ResourceTag/bnk-cloud-deploy/cluster" = local.name }
  ec2_arn = "arn:${data.aws_partition.p.partition}:ec2:${local.aws.region}:${data.aws_caller_identity.me.account_id}"
}

resource "aws_iam_role_policy" "cne_controller" {
  name = "cloud-mode"
  role = aws_iam_role.cne_controller.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Discover"
        Effect = "Allow"
        Action = ["ec2:DescribeVpcs", "ec2:DescribeSubnets", "ec2:DescribeRouteTables", "ec2:DescribeNetworkInterfaces",
          "ec2:DescribeSecurityGroups", "ec2:DescribeInstances", "ec2:DescribeInstanceTypes", "ec2:DescribeTags",
        "ec2:DescribeAvailabilityZones"]
        Resource = "*"
      },
      {
        Sid    = "OwnEnisOnly"
        Effect = "Allow"
        Action = ["ec2:AssignPrivateIpAddresses", "ec2:UnassignPrivateIpAddresses", "ec2:ModifyNetworkInterfaceAttribute",
        "ec2:AttachNetworkInterface", "ec2:DetachNetworkInterface", "ec2:DeleteNetworkInterface"]
        Resource  = "*"
        Condition = { StringEquals = local.own_tag }
      },
      {
        Sid       = "AttachToOwnInstances"
        Effect    = "Allow"
        Action    = ["ec2:AttachNetworkInterface", "ec2:DetachNetworkInterface"]
        Resource  = "${local.ec2_arn}:instance/*"
        Condition = { StringEquals = { "aws:ResourceTag/eks:cluster-name" = local.name } }
      },
      {
        Sid    = "CreateEnisInOwnSubnets"
        Effect = "Allow"
        Action = ["ec2:CreateNetworkInterface"]
        Resource = concat(
          ["${local.ec2_arn}:network-interface/*", "${local.ec2_arn}:security-group/${aws_security_group.tmm_data.id}"],
          ["${local.ec2_arn}:subnet/${aws_subnet.tmm_ext.id}"], [for s in aws_subnet.tmm_int : "${local.ec2_arn}:subnet/${s.id}"]
        )
      },
      {
        Sid       = "TagOnlyAtCreate"
        Effect    = "Allow"
        Action    = ["ec2:CreateTags"]
        Resource  = "${local.ec2_arn}:network-interface/*"
        Condition = { StringEquals = { "ec2:CreateAction" = "CreateNetworkInterface" } }
      },
      {
        Sid       = "OwnRouteTablesOnly"
        Effect    = "Allow"
        Action    = ["ec2:CreateRoute", "ec2:DeleteRoute", "ec2:ReplaceRoute"]
        Resource  = "${local.ec2_arn}:route-table/*"
        Condition = { StringEquals = local.own_tag }
      },
    ]
  })
}

# The installer (pipeline job or Argo CD hook Job): checks it runs in this cluster, reads its facts and puts the
# IPAM-allocated self IP on TMM's ENI. Nothing else.
resource "aws_iam_role" "installer" {
  name                 = "${local.name}-installer"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy   = local.irsa_trust.installer
}

resource "aws_iam_role_policy" "installer" {
  name = "install"
  role = aws_iam_role.installer.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["ssm:GetParameter"], Resource = aws_ssm_parameter.facts.arn },
      # preflight's assert_cluster: in a pod it matches this cluster's CA (installer/lib/common.sh)
      { Effect = "Allow", Action = ["eks:DescribeCluster"], Resource = module.eks.cluster_arn },
      { Effect = "Allow", Action = ["ec2:DescribeNetworkInterfaces"], Resource = "*" },
      {
        Effect   = "Allow"
        Action   = ["ec2:AssignPrivateIpAddresses", "ec2:UnassignPrivateIpAddresses"]
        Resource = [for e in aws_network_interface.tmm : e.arn]
      },
    ]
  })
}

# TMM node: the routes TMM programs for its VPC leg.
resource "aws_iam_policy" "tmm_routes" {
  name = "${local.name}-tmm-routes"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["ec2:DescribeRouteTables", "ec2:DescribeVpcs", "ec2:DescribeSubnets", "ec2:DescribeNetworkInterfaces"]
        Resource = "*"
      },
      {
        Effect    = "Allow"
        Action    = ["ec2:CreateRoute", "ec2:DeleteRoute", "ec2:ReplaceRoute", "ec2:ModifyNetworkInterfaceAttribute"]
        Resource  = ["${local.ec2_arn}:route-table/*", "${local.ec2_arn}:network-interface/*"]
        Condition = { StringEquals = local.own_tag }
      },
    ]
  })
}

resource "aws_iam_role" "ebs_csi" {
  name                 = "${local.name}-ebs-csi"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "pods.eks.amazonaws.com" }, Action = ["sts:AssumeRole", "sts:TagSession"] }]
  })
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:${data.aws_partition.p.partition}:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}
