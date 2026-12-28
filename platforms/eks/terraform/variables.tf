variable "cluster_file" {
  type        = string
  description = "Path to clusters/<name>.yaml. The only input: everything else is read from it."
}

variable "admin_role_arns" {
  type        = list(string)
  default     = []
  description = "IAM role ARNs that get EKS cluster-admin access (e.g. the SSO admin role, the pipeline apply role)."
}

variable "permissions_boundary_arn" {
  type        = string
  default     = null
  description = "Boundary every IAM role here must carry (infra/bootstrap output). Required when the pipeline's apply role creates the stack."
}

variable "gpu_override" {
  type        = string
  default     = ""
  description = "\"\" follows gpu_nodes.enabled in the cluster file; \"on\"/\"off\" force it for one run (the e2e window). The next plain apply returns to git."
  validation {
    condition     = contains(["", "on", "off"], var.gpu_override)
    error_message = "gpu_override must be \"\", \"on\" or \"off\"."
  }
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


  gpu = merge(try(local.aws.gpu_nodes, { enabled = false }),
  var.gpu_override == "" ? {} : { enabled = var.gpu_override == "on" })

  # API endpoint: private by default. A public endpoint needs explicit CIDRs; 0.0.0.0/0 needs an
  # explicit acknowledgement (GitHub-hosted runners have no fixed egress IP: prefer a self-hosted
  # runner in the VPC, or a fixed-egress runner, for production).
  api_cidrs   = try(local.aws.api_allowed_cidrs, [])
  api_public  = length(local.api_cidrs) > 0
  api_open_ok = !contains(local.api_cidrs, "0.0.0.0/0") || try(local.aws.api_public_open_ack, false)
}
