# EKS needs two AZs for the control plane. TMM's data-path subnets live in the first AZ only,
# next to the TMM node (an ENI attaches only to an instance in its own AZ).
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name = local.name
  cidr = local.aws.vpc_cidr
  azs  = local.azs

  public_subnets  = [for i, _ in local.azs : cidrsubnet(local.aws.vpc_cidr, 8, 1 + i)]
  private_subnets = [for i, _ in local.azs : cidrsubnet(local.aws.vpc_cidr, 8, 11 + i)]

  enable_nat_gateway     = true
  single_nat_gateway     = try(local.aws.single_nat_gateway, true) # one per AZ in production
  one_nat_gateway_per_az = !try(local.aws.single_nat_gateway, true)
  enable_dns_hostnames   = true
  enable_dns_support     = true

  public_subnet_tags  = { "kubernetes.io/role/elb" = "1" }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = "1" }
}

# TMM data path: on the private (NAT) route table, so self-IP / SNAT egress reaches the internet.
resource "aws_subnet" "tmm_ext" {
  vpc_id            = module.vpc.vpc_id
  cidr_block        = local.ext_cidr
  availability_zone = local.az0
  tags              = { Name = "${local.name}-tmm-ext" }
}

resource "aws_subnet" "tmm_int" {
  count             = local.dual ? 1 : 0
  vpc_id            = module.vpc.vpc_id
  cidr_block        = local.int_cidr
  availability_zone = local.az0
  tags              = { Name = "${local.name}-tmm-int" }
}

resource "aws_route_table_association" "tmm_ext" {
  subnet_id      = aws_subnet.tmm_ext.id
  route_table_id = module.vpc.private_route_table_ids[0]
}

resource "aws_route_table_association" "tmm_int" {
  count          = local.dual ? 1 : 0
  subnet_id      = aws_subnet.tmm_int[0].id
  route_table_id = module.vpc.private_route_table_ids[0]
}

# TMM's data-plane security group. Clients reach Gateway VIPs from inside the VPC (other subnets,
# peered networks); tighten client_cidrs in the cluster file for production.
resource "aws_security_group" "tmm_data" {
  name        = "${local.name}-tmm-data"
  description = "BNK TMM data plane"
  vpc_id      = module.vpc.vpc_id
  tags        = { Name = "${local.name}-tmm-data" }
}

resource "aws_vpc_security_group_ingress_rule" "tmm_self" {
  security_group_id            = aws_security_group.tmm_data.id
  referenced_security_group_id = aws_security_group.tmm_data.id
  ip_protocol                  = "-1"
}

resource "aws_vpc_security_group_ingress_rule" "tmm_clients" {
  for_each          = toset(try(local.aws.tmm.client_cidrs, [local.aws.vpc_cidr]))
  security_group_id = aws_security_group.tmm_data.id
  cidr_ipv4         = each.value
  ip_protocol       = "-1"
}

resource "aws_vpc_security_group_ingress_rule" "tmm_from_cluster" {
  security_group_id            = aws_security_group.tmm_data.id
  referenced_security_group_id = module.eks.cluster_primary_security_group_id
  ip_protocol                  = "-1"
}

resource "aws_vpc_security_group_ingress_rule" "cluster_from_tmm" {
  security_group_id            = module.eks.cluster_primary_security_group_id
  referenced_security_group_id = aws_security_group.tmm_data.id
  ip_protocol                  = "-1"
}

resource "aws_vpc_security_group_egress_rule" "tmm_all" {
  security_group_id = aws_security_group.tmm_data.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}
