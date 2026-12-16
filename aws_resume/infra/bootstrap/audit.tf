# -----------------------------------------------------------------------------
# Audit trail (SEC-007). The account had no CloudTrail trail before this, so
# nothing older than CloudTrail's built-in 90-day event history was kept.
# -----------------------------------------------------------------------------

locals {
  trail_name = "${local.bootstrap_prefix}-trail"

  # Built by hand rather than taken from aws_cloudtrail.main.arn: the bucket
  # policy must exist BEFORE the trail (CloudTrail checks it can write on
  # create), so the policy can't reference the trail resource.
  trail_arn = "arn:aws:cloudtrail:${var.aws_region}:${local.account_id}:trail/${local.trail_name}"
}

# Multi-region, management events only (no S3/Lambda data events, which are
# billed per event). The first copy of management events is free.
#
# SSE-S3 instead of a KMS key: same reasoning as the state bucket (overview
# §4.5) - $1/month for a key, and the logs hold no secrets. Log file
# validation (signed digest files) is what makes tampering detectable.
#tfsec:ignore:aws-cloudtrail-enable-at-rest-encryption
#tfsec:ignore:aws-cloudtrail-ensure-cloudwatch-integration
resource "aws_cloudtrail" "main" {
  #checkov:skip=CKV_AWS_35:SSE-S3, a KMS key isn't worth $1/month for logs without secrets
  #checkov:skip=CKV_AWS_252:No SNS per log file; alerts come from EventBridge rules instead
  #checkov:skip=CKV2_AWS_10:No CloudWatch Logs delivery (ingestion is billed); EventBridge covers alerting
  name                          = local.trail_name
  s3_bucket_name                = aws_s3_bucket.trail_logs.id
  is_multi_region_trail         = true
  include_global_service_events = true # IAM, STS, CloudFront: logged in us-east-1
  enable_log_file_validation    = true

  depends_on = [aws_s3_bucket_policy.trail_logs_policy]
}

# Finds resources shared outside the account (public buckets, roles
# assumable by other accounts, etc.). The account-level analyzer is free.
resource "aws_accessanalyzer_analyzer" "account" {
  analyzer_name = "${local.bootstrap_prefix}-analyzer"
  type          = "ACCOUNT"
}

# -----------------------------------------------------------------------------
# CloudTrail log bucket - YOUR PART (pair-programming exercise)
# -----------------------------------------------------------------------------
#
# Mostly the same shape as the state bucket you wrote in state.tf, plus one
# new concept: a bucket policy that lets an AWS *service* (CloudTrail) write
# to it, pinned to exactly one trail. Delete each TODO as you go.
#

resource "aws_s3_bucket" "trail_logs" {
  bucket = "${local.bootstrap_prefix}-trail-${local.account_id}"

  lifecycle {
    prevent_destroy = true
  }
}



resource "aws_s3_bucket_versioning" "trail_logs_versioning" {
  bucket = aws_s3_bucket.trail_logs.id
  versioning_configuration {
    status = "Enabled"
  }
}
#tfsec:ignore:aws-s3-encryption-customer-key
resource "aws_s3_bucket_server_side_encryption_configuration" "s3_trail_logs_encryption" {
  bucket = aws_s3_bucket.trail_logs.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "s3_trail_logs_public_access_block" {
  bucket = aws_s3_bucket.trail_logs.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "s3_trail_logs_ownership_controls" {
  bucket = aws_s3_bucket.trail_logs.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}


resource "aws_s3_bucket_lifecycle_configuration" "trail_logs_lifecycle" {
  bucket = aws_s3_bucket.trail_logs.id

  # Ensure versioning is enabled before applying noncurrent rules
  depends_on = [aws_s3_bucket_versioning.trail_logs_versioning]

  rule {
    id = "noncurrent-expiration"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 30
    }

    status = "Enabled"
  }

  rule {
    id = "current-expiration"

    filter {}

    expiration {
      days = 365
    }

    status = "Enabled"
  }

}


data "aws_iam_policy_document" "trail_logs_policy" {
  statement {
    sid    = "AWSCloudTrailAclCheck"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.trail_logs.arn]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }

  statement {
    sid    = "AWSCloudTrailWrite"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.trail_logs.arn}/AWSLogs/${local.account_id}/*"]

    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }

  statement {
    sid    = "DenyInsecureTransport"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }

    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.trail_logs.arn,
      "${aws_s3_bucket.trail_logs.arn}/*",
    ]
  }

  statement {
    sid    = "DenyLogDeletion"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = [
      "s3:DeleteObject",
      "s3:DeleteObjectVersion",
    ]
    resources = ["${aws_s3_bucket.trail_logs.arn}/*"]
  }
}

resource "aws_s3_bucket_policy" "trail_logs_policy" {
  bucket = aws_s3_bucket.trail_logs.id
  policy = data.aws_iam_policy_document.trail_logs_policy.json
}

