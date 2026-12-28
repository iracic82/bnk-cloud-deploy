output "state_bucket" { value = aws_s3_bucket.state.bucket }
output "plan_role_arn" { value = aws_iam_role.plan.arn }
output "apply_role_arn" { value = aws_iam_role.apply.arn }
output "github_variables" {
  description = "Set these as GitHub repository variables (not secrets: none of them is sensitive)."
  value = {
    AWS_REGION                   = var.region
    AWS_PLAN_ROLE_ARN            = aws_iam_role.plan.arn
    AWS_APPLY_ROLE_ARN           = aws_iam_role.apply.arn
    TF_STATE_BUCKET              = aws_s3_bucket.state.bucket
    AWS_PERMISSIONS_BOUNDARY_ARN = aws_iam_policy.boundary.arn
    RUNNER_IMAGE_REPO            = aws_ecr_repository.runner.repository_url
  }
}
