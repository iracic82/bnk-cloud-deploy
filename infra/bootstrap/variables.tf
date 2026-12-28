variable "region" {
  type    = string
  default = "us-east-1"
}

variable "github_repository" {
  type        = string
  description = "owner/name of the repository whose workflows may assume the roles."
}

variable "github_subject_prefix" {
  type        = string
  default     = ""
  description = <<-EOT
    OIDC "sub" prefix GitHub puts in this repository's tokens. Empty = "repo:<github_repository>".
    Repositories with immutable subjects (GitHub's default for new repos) use owner and repo IDs:
    gh api repos/<owner>/<repo>/actions/oidc/customization/sub -q .sub_claim_prefix
    (e.g. "repo:owner@123/name@456"). IDs survive renames and cannot be taken by a new repo of the same name.
  EOT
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
