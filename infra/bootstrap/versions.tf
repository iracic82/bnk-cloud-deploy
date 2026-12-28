terraform {
  required_version = ">= 1.10" # S3 native state locking (use_lockfile)
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  # Bootstrap keeps local state on purpose: it creates the bucket every other stack stores state in.
  # Run it once per AWS account from a workstation, then commit nothing but the outputs you need.
}

provider "aws" {
  region = var.region
  default_tags { tags = var.tags }
}

data "aws_caller_identity" "me" {}
data "aws_partition" "p" {}
