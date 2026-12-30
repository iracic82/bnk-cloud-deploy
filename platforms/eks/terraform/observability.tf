# Trace store for apps/observability in mode bundled: Tempo (tempo-distributed) keeps traces in S3,
# reached through EKS Pod Identity, so its ingesters, queriers and compactor scale out and share one
# store. Created only when the cluster file asks for bundled observability; mode off or external
# creates nothing here.
locals {
  obs_bundled = try(local.c.observability.mode, "off") == "bundled"
  # Tempo's own retention (compactor) deletes blocks first; the lifecycle rule is the backstop.
  trace_days = tonumber(trimsuffix(try(local.c.observability.tempo.retention_days, 7), "d"))
}

resource "aws_s3_bucket" "traces" {
  count         = local.obs_bundled ? 1 : 0
  bucket        = "${local.name}-traces-${data.aws_caller_identity.me.account_id}"
  force_destroy = true # traces are telemetry, not records: teardown must not stop on a non-empty bucket
}

resource "aws_s3_bucket_public_access_block" "traces" {
  count                   = local.obs_bundled ? 1 : 0
  bucket                  = aws_s3_bucket.traces[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "traces" {
  count  = local.obs_bundled ? 1 : 0
  bucket = aws_s3_bucket.traces[0].id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "traces" {
  count  = local.obs_bundled ? 1 : 0
  bucket = aws_s3_bucket.traces[0].id
  rule {
    id     = "expire"
    status = "Enabled"
    filter {}
    expiration { days = local.trace_days + 1 }
    abort_incomplete_multipart_upload { days_after_initiation = 1 }
  }
}

resource "aws_s3_bucket_policy" "traces" {
  count  = local.obs_bundled ? 1 : 0
  bucket = aws_s3_bucket.traces[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "TLSOnly"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.traces[0].arn, "${aws_s3_bucket.traces[0].arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
}

resource "aws_iam_role" "tempo" {
  count                = local.obs_bundled ? 1 : 0
  name                 = "${local.name}-tempo"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "pods.eks.amazonaws.com" }, Action = ["sts:AssumeRole", "sts:TagSession"] }]
  })
}

resource "aws_iam_role_policy" "tempo" {
  count = local.obs_bundled ? 1 : 0
  name  = "trace-store"
  role  = aws_iam_role.tempo[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["s3:ListBucket", "s3:GetBucketLocation"], Resource = aws_s3_bucket.traces[0].arn },
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:GetObjectTagging", "s3:PutObjectTagging"], Resource = "${aws_s3_bucket.traces[0].arn}/*" },
    ]
  })
}

# Every Tempo component runs as the chart's one service account, "tempo" (serviceAccount.name).
resource "aws_eks_pod_identity_association" "tempo" {
  count           = local.obs_bundled ? 1 : 0
  cluster_name    = module.eks.cluster_name
  namespace       = "monitoring"
  service_account = "tempo"
  role_arn        = aws_iam_role.tempo[0].arn
}
