locals {
  account = data.aws_caller_identity.me.account_id
  bucket  = "${var.name_prefix}-tfstate-${local.account}-${var.region}"
  oidc    = "token.actions.githubusercontent.com"
  arn     = data.aws_partition.p.partition
}

# ---- remote state: versioned, encrypted, private, TLS only; locking is the lockfile in the bucket ----
resource "aws_s3_bucket" "state" {
  bucket = local.bucket
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "aws:kms" }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "TLSOnly"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
}

# ---- GitHub Actions federation: no long-lived AWS keys anywhere ----
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://${local.oidc}"
  client_id_list = ["sts.amazonaws.com"]
}

# plan: read-only, any pull request or branch of this repository
data "aws_iam_policy_document" "trust_plan" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc}:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "${local.oidc}:sub"
      values   = ["repo:${var.github_repository}:*"]
    }
  }
}

# apply: only jobs bound to a protected GitHub environment (required reviewers = the approval gate)
data "aws_iam_policy_document" "trust_apply" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc}:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc}:sub"
      values   = [for e in var.apply_environments : "repo:${var.github_repository}:environment:${e}"]
    }
  }
}

resource "aws_iam_role" "plan" {
  name                 = "${var.name_prefix}-gha-plan"
  assume_role_policy   = data.aws_iam_policy_document.trust_plan.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "plan_ro" {
  role       = aws_iam_role.plan.name
  policy_arn = "arn:${local.arn}:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role" "apply" {
  name                 = "${var.name_prefix}-gha-apply"
  assume_role_policy   = data.aws_iam_policy_document.trust_apply.json
  max_session_duration = 7200 # an EKS create + BNK install fits in two hours
}

# state access for both roles (plan also takes the lock: terraform plan locks state)
data "aws_iam_policy_document" "state" {
  statement {
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.state.arn]
  }
  statement {
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.state.arn}/*"]
  }
}

resource "aws_iam_policy" "state" {
  name   = "${var.name_prefix}-tfstate"
  policy = data.aws_iam_policy_document.state.json
}

resource "aws_iam_role_policy_attachment" "plan_state" {
  role       = aws_iam_role.plan.name
  policy_arn = aws_iam_policy.state.arn
}

resource "aws_iam_role_policy_attachment" "apply_state" {
  role       = aws_iam_role.apply.name
  policy_arn = aws_iam_policy.state.arn
}

# What the EKS stack creates: network, cluster, node groups, add-ons, and IAM limited to the prefix.
data "aws_iam_policy_document" "apply" {
  statement {
    sid = "Platform"
    actions = [
      "ec2:*", "eks:*", "autoscaling:*", "elasticloadbalancing:*",
      "logs:*", "kms:*", "ssm:GetParameter", "ssm:GetParameters",
      "sts:GetCallerIdentity",
    ]
    resources = ["*"]
  }
  statement {
    sid     = "IamUnderPrefix"
    actions = ["iam:*"]
    resources = [
      "arn:${local.arn}:iam::${local.account}:role/${var.name_prefix}*",
      "arn:${local.arn}:iam::${local.account}:policy/${var.name_prefix}*",
      "arn:${local.arn}:iam::${local.account}:instance-profile/${var.name_prefix}*",
      "arn:${local.arn}:iam::${local.account}:oidc-provider/oidc.eks.*",
    ]
  }
  statement {
    sid       = "IamRead"
    actions   = ["iam:Get*", "iam:List*", "iam:CreateServiceLinkedRole"]
    resources = ["*"]
  }
  statement {
    sid       = "PassOnlyPrefixedRoles"
    actions   = ["iam:PassRole"]
    resources = ["arn:${local.arn}:iam::${local.account}:role/${var.name_prefix}*"]
  }
}

resource "aws_iam_policy" "apply" {
  name   = "${var.name_prefix}-gha-apply"
  policy = data.aws_iam_policy_document.apply.json
}

resource "aws_iam_role_policy_attachment" "apply" {
  role       = aws_iam_role.apply.name
  policy_arn = aws_iam_policy.apply.arn
}
