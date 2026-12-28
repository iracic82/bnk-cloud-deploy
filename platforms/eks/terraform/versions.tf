terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
    tls = { source = "hashicorp/tls", version = "~> 4.0" }
  }
  # Partial backend: the pipeline passes bucket, key (eks/<cluster>.tfstate) and region at init.
  backend "s3" {
    use_lockfile = true
    encrypt      = true
  }
}

# Credentials come from the environment only: GitHub OIDC in CI, or for a workstation
#   eval "$(aws configure export-credentials --profile <sso-profile> --format env)"
# (the provider's own SSO refresh is unreliable with long applies).
provider "aws" {
  region = local.aws.region
  default_tags {
    tags = {
      "bnk-cloud-deploy/cluster" = local.c.name
      "bnk-cloud-deploy/managed" = "true"
    }
  }
}

data "aws_caller_identity" "me" {}
data "aws_partition" "p" {}
