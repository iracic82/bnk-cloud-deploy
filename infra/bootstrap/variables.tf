variable "region" {
  type    = string
  default = "us-east-1"
}

variable "github_repository" {
  type        = string
  description = "owner/name of the repository whose workflows may assume the roles."
}

variable "name_prefix" {
  type        = string
  default     = "bnk-eks"
  description = "Prefix for every IAM role, IAM policy and cluster the pipeline may manage."
}

variable "apply_environments" {
  type        = list(string)
  default     = ["bnk-eks", "bnk-eks-destroy"]
  description = "GitHub environments whose jobs may assume the apply role (deploy/e2e, and destroy/teardown). Protect them with required reviewers."
}

variable "tags" {
  type    = map(string)
  default = { "app.kubernetes.io/part-of" = "bnk-cloud-deploy" }
}
