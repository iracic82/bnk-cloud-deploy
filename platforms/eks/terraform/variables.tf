variable "cluster_file" {
  type        = string
  description = "Path to clusters/<name>.yaml. The only input: everything else is read from it."
}

variable "admin_role_arns" {
  type        = list(string)
  default     = []
  description = "IAM role ARNs that get EKS cluster-admin access (e.g. the SSO admin role, the pipeline apply role)."
}

locals {
  c   = yamldecode(file(var.cluster_file))
  aws = local.c.aws

  name = local.c.name
  azs  = local.aws.azs
  az0  = local.azs[0]

  # Subnet plan, all /24 inside the VPC /16 (BNK derives self IP .240, listener pool .100-.199 and the
  # gateway .1 by octet, so data-path subnets must be /24):
  #   10.x.1-9.0    public (one per AZ)    10.x.11-19.0  private (one per AZ, nodes)
  #   10.x.10.0     TMM external           10.x.20.0     TMM internal (optional)
  public_cidrs  = [for i, _ in local.azs : cidrsubnet(local.aws.vpc_cidr, 8, 1 + i)]
  private_cidrs = [for i, _ in local.azs : cidrsubnet(local.aws.vpc_cidr, 8, 11 + i)]
  ext_cidr      = cidrsubnet(local.aws.vpc_cidr, 8, 10)
  int_cidr      = cidrsubnet(local.aws.vpc_cidr, 8, 20)
  dual          = try(local.aws.tmm.internal_interface, false)


  gpu = try(local.aws.gpu_nodes, { enabled = false })
}
