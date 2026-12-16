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
# TODO 1. Bucket: resource name `trail_logs`, bucket name
#         "${local.bootstrap_prefix}-trail-${local.account_id}",
#         `prevent_destroy = true`. No tags block (default_tags covers it).
resource "aws_s3_bucket" "trail_logs" {
  bucket = "${local.bootstrap_prefix}-trail-${local.account_id}"

  lifecycle {
    prevent_destroy = true
  }
}


# TODO 2. Versioning enabled, SSE-S3 (with the same #tfsec:ignore comment +
#         reason you used in state.tf), all four public access block flags,
#         ownership `BucketOwnerEnforced`.
#         (Same as state.tf - copy your own work, keep resource names
#         consistent, e.g. `trail_logs`.)
#tfsec:ignore:aws-s3-encryption-customer-key
resource "aws_s3_bucket_versioning" "trail_logs_versioning" {
  bucket = aws_s3_bucket.trail_logs.id
  versioning_configuration {
    status = "Enabled"
  }
}

# TODO 3. ONE lifecycle configuration with two rules (remember the lesson
#         from the state bucket: one resource, several `rule` blocks):
#         a) expire current log objects after 365 days;
#         b) expire noncurrent versions after 30 days.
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

    transition {
      days          = 365
      storage_class = "STANDARD_IA"
    }

    status = "Enabled"
  }

}


# TODO 4. Bucket policy (data "aws_iam_policy_document" + aws_s3_bucket_policy,
#         resource name `trail_logs` so the trail's depends_on above works).
#         Four statements:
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

#         a) "AWSCloudTrailAclCheck" - Allow, principal type "Service",
#            identifiers ["cloudtrail.amazonaws.com"], action
#            "s3:GetBucketAcl", resource = the bucket ARN.
#            Condition StringEquals "aws:SourceArn" = local.trail_arn.
#
#         b) "AWSCloudTrailWrite" - Allow, same principal, action
#            "s3:PutObject", resource =
#            "${<bucket ARN>}/AWSLogs/${local.account_id}/*".
#            Two conditions: StringEquals "s3:x-amz-acl" =
#            "bucket-owner-full-control", and StringEquals
#            "aws:SourceArn" = local.trail_arn.
#
#         c) "DenyInsecureTransport" - same as your state bucket.
#
#         d) "DenyLogDeletion" - Deny, principal "*", actions
#            ["s3:DeleteObject", "s3:DeleteObjectVersion"], resource =
#            "<bucket ARN>/*". Nobody - not even admin - can delete logs
#            through the API. (The lifecycle rules still work: S3 expires
#            objects itself, which a bucket policy doesn't block.)
#
#         Questions to answer in your PR description:
#         - Why the aws:SourceArn condition on (a) and (b)? What could go
#           wrong without it? (Hint: "confused deputy".)
#         - With (d) in place, how would you delete this bucket if you
#           ever needed to?
#
# When done: `terraform fmt && terraform validate`, then ask Claude to review.
