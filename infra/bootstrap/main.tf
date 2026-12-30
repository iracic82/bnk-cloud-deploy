locals {
  account = data.aws_caller_identity.me.account_id
  bucket  = "${var.name_prefix}-tfstate-${local.account}-${var.region}"
  oidc    = "token.actions.githubusercontent.com"
  arn     = data.aws_partition.p.partition
  sub     = var.github_subject_prefix != "" ? var.github_subject_prefix : "repo:${var.github_repository}"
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
      values   = ["${local.sub}:pull_request", "${local.sub}:ref:refs/heads/main"]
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
      values   = [for e in var.apply_environments : "${local.sub}:environment:${e}"]
    }
  }
}

resource "aws_iam_role" "plan" {
  name                 = "bnk-cloud-deploy-gha-plan"
  assume_role_policy   = data.aws_iam_policy_document.trust_plan.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "plan_ro" {
  role       = aws_iam_role.plan.name
  policy_arn = "arn:${local.arn}:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role" "apply" {
  name                 = "bnk-cloud-deploy-gha-apply"
  assume_role_policy   = data.aws_iam_policy_document.trust_apply.json
  max_session_duration = 21600 # e2e with the production benchmark: up to 6 h (e2e.yml asks for 21600)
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
  name   = "bnk-cloud-deploy-tfstate"
  policy = data.aws_iam_policy_document.state.json
}

# plan reads state and takes the lock (terraform plan locks); it can never rewrite or delete state
data "aws_iam_policy_document" "state_read" {
  statement {
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.state.arn]
  }
  statement {
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.state.arn}/*"]
  }
  statement {
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.state.arn}/*.tflock"]
  }
}

resource "aws_iam_policy" "state_read" {
  name   = "bnk-cloud-deploy-tfstate-read"
  policy = data.aws_iam_policy_document.state_read.json
}

resource "aws_iam_role_policy_attachment" "plan_state" {
  role       = aws_iam_role.plan.name
  policy_arn = aws_iam_policy.state_read.arn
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
      "logs:*", "kms:*", "ssm:GetParameter", "ssm:GetParameters", "ssm:DescribeParameters",
      "sts:GetCallerIdentity", "ecr:GetAuthorizationToken",
    ]
    resources = ["*"]
  }
  # The facts parameter each cluster stack writes (platforms/eks/terraform/facts.tf)
  statement {
    sid = "ClusterFacts"
    actions = ["ssm:PutParameter", "ssm:DeleteParameter", "ssm:AddTagsToResource", "ssm:RemoveTagsFromResource",
    "ssm:ListTagsForResource", "ssm:GetParameterHistory"]
    resources = ["arn:${local.arn}:ssm:${var.region}:${local.account}:parameter/bnk-cloud-deploy/*"]
  }
  # The installer runner image (Argo CD mode): EKS nodes pull it with their own ECR read access
  statement {
    sid = "PushRunnerImage"
    actions = ["ecr:BatchCheckLayerAvailability", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart",
    "ecr:CompleteLayerUpload", "ecr:PutImage", "ecr:BatchGetImage", "ecr:DescribeImages", "ecr:GetDownloadUrlForLayer"]
    resources = [aws_ecr_repository.runner.arn]
  }
  # Roles the stacks create must carry the boundary, and nobody can take it off: the apply role can
  # create roles for EKS, nodes and IRSA, but never one with more power than the boundary.
  statement {
    sid       = "CreateRolesOnlyWithBoundary"
    actions   = ["iam:CreateRole", "iam:PutRolePolicy", "iam:AttachRolePolicy", "iam:DetachRolePolicy", "iam:DeleteRolePolicy", "iam:PutRolePermissionsBoundary"]
    resources = ["arn:${local.arn}:iam::${local.account}:role/${var.name_prefix}*"]
    condition {
      test     = "StringEquals"
      variable = "iam:PermissionsBoundary"
      values   = [aws_iam_policy.boundary.arn]
    }
  }
  statement {
    sid = "ManagePrefixedRoles"
    actions = [
      "iam:DeleteRole", "iam:TagRole", "iam:UntagRole", "iam:UpdateRole", "iam:UpdateAssumeRolePolicy",
      "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile", "iam:AddRoleToInstanceProfile",
      "iam:RemoveRoleFromInstanceProfile", "iam:TagInstanceProfile",
    ]
    resources = [
      "arn:${local.arn}:iam::${local.account}:role/${var.name_prefix}*",
      "arn:${local.arn}:iam::${local.account}:instance-profile/${var.name_prefix}*",
    ]
  }
  statement {
    sid       = "ManagePrefixedPolicies"
    actions   = ["iam:CreatePolicy", "iam:DeletePolicy", "iam:CreatePolicyVersion", "iam:DeletePolicyVersion", "iam:TagPolicy", "iam:UntagPolicy"]
    resources = ["arn:${local.arn}:iam::${local.account}:policy/${var.name_prefix}*"]
  }
  statement {
    sid       = "EksOidcProviders"
    actions   = ["iam:CreateOpenIDConnectProvider", "iam:DeleteOpenIDConnectProvider", "iam:TagOpenIDConnectProvider", "iam:UpdateOpenIDConnectProviderThumbprint"]
    resources = ["arn:${local.arn}:iam::${local.account}:oidc-provider/oidc.eks.*"]
  }
  statement {
    sid       = "NeverLoosenTheGuardrails"
    effect    = "Deny"
    actions   = ["iam:DeleteRolePermissionsBoundary", "iam:CreatePolicyVersion", "iam:DeletePolicy", "iam:SetDefaultPolicyVersion", "iam:PutRolePolicy", "iam:AttachRolePolicy", "iam:UpdateAssumeRolePolicy"]
    resources = [aws_iam_policy.boundary.arn, "arn:${local.arn}:iam::${local.account}:role/bnk-cloud-deploy-*", "arn:${local.arn}:iam::${local.account}:policy/bnk-cloud-deploy-*"]
  }
  statement {
    sid       = "IamRead"
    actions   = ["iam:Get*", "iam:List*", "iam:CreateServiceLinkedRole"]
    resources = ["*"]
  }
  # Each cluster's trace bucket (platforms/eks/terraform/observability.tf, observability.mode bundled):
  # only buckets named <prefix>-*-traces-<account>, so the pipeline still cannot touch any other bucket.
  statement {
    sid     = "ClusterTraceBuckets"
    actions = ["s3:*"]
    resources = [
      "arn:${local.arn}:s3:::${var.name_prefix}-*-traces-${local.account}",
      "arn:${local.arn}:s3:::${var.name_prefix}-*-traces-${local.account}/*",
    ]
  }
  statement {
    sid       = "PassOnlyPrefixedRoles"
    actions   = ["iam:PassRole"]
    resources = ["arn:${local.arn}:iam::${local.account}:role/${var.name_prefix}*"]
  }
}

resource "aws_iam_policy" "apply" {
  name   = "bnk-cloud-deploy-gha-apply"
  policy = data.aws_iam_policy_document.apply.json
}

resource "aws_iam_role_policy_attachment" "apply" {
  role       = aws_iam_role.apply.name
  policy_arn = aws_iam_policy.apply.arn
}

# The ceiling for every role the EKS stack creates (cluster, nodes, IRSA, CSI). Workloads get AWS
# service access, never IAM, Organizations or account-level changes.
resource "aws_iam_policy" "boundary" {
  name = "bnk-cloud-deploy-boundary"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Workloads"
        Effect = "Allow"
        Action = ["ec2:*", "eks:*", "ecr:Get*", "ecr:BatchGet*", "ecr:BatchCheckLayerAvailability", "ecr:Describe*", "ecr:List*",
          "elasticloadbalancing:*", "autoscaling:Describe*", "logs:*", "ssm:GetParameter*", "kms:Decrypt",
          "kms:CreateGrant", "kms:GenerateDataKey*", "kms:DescribeKey", "sts:AssumeRoleWithWebIdentity", "sts:TagSession",
          # AmazonEKSWorkerNodePolicy: the node's pod identity agent ("eks-auth" is not covered by "eks:*")
          "eks-auth:AssumeRoleForPodIdentity",
          # AmazonEKSClusterPolicy: the cluster role resizes managed node group ASGs
        "autoscaling:UpdateAutoScalingGroup"]
        Resource = "*"
      },
      # AmazonEKSClusterPolicy: the first type=LoadBalancer Service creates ELB's service-linked role
      {
        Sid       = "ElbServiceLinkedRole", Effect = "Allow", Action = "iam:CreateServiceLinkedRole", Resource = "*"
        Condition = { StringEquals = { "iam:AWSServiceName" = "elasticloadbalancing.amazonaws.com" } }
      },
      # Everything else in IAM stays denied: a missing iam:AWSServiceName matches StringNotEquals.
      {
        Sid       = "NoIam", Effect = "Deny", Action = "iam:*", Resource = "*"
        Condition = { StringNotEquals = { "iam:AWSServiceName" = "elasticloadbalancing.amazonaws.com" } }
      },
      # Tempo (observability.mode bundled) reads and writes its own cluster's trace bucket, nothing else in S3
      {
        Sid      = "TraceBucketsOnly", Effect = "Allow",
        Action   = ["s3:ListBucket", "s3:GetBucketLocation", "s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:GetObjectTagging", "s3:PutObjectTagging"]
        Resource = ["arn:${local.arn}:s3:::${var.name_prefix}-*-traces-${local.account}", "arn:${local.arn}:s3:::${var.name_prefix}-*-traces-${local.account}/*"]
      },
      { Sid = "NoOrgOrAccount", Effect = "Deny", Action = ["organizations:*", "account:*"], Resource = "*" },
    ]
  })
}

output "permissions_boundary_arn" { value = aws_iam_policy.boundary.arn }

# Installer runner image for Argo CD mode. Private like the repo; EKS nodes pull it with the ECR read
# access their node role already has, so the cluster needs no registry credentials.
resource "aws_ecr_repository" "runner" {
  name                 = "bnk-cloud-deploy-runner"
  image_tag_mutability = "IMMUTABLE"
  image_scanning_configuration { scan_on_push = true }
  encryption_configuration { encryption_type = "AES256" }
}

resource "aws_ecr_lifecycle_policy" "runner" {
  repository = aws_ecr_repository.runner.name
  policy = jsonencode({ rules = [{ rulePriority = 1, description = "keep the last 30 images",
  selection = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 30 }, action = { type = "expire" } }] })
}
