# -----------------------------------------------------------------------------
# Terraform remote-state bucket - YOUR PART (pair-programming exercise)
# -----------------------------------------------------------------------------
#
# The main stack (and later the edge-plan module) stores its state here.
# Spec from ADR-0007, plus one hardening item from the security review.
# Write each numbered item as its own resource; delete each TODO as you go.
#
# Reference: tf_pr_reviewer/bootstrap/main.tf has a similar bucket. It covers
# items 1-4 (and uses a DynamoDB lock table, which you must NOT copy - see
# the note at the bottom).
#
# S3 state bucket to hold state for aws resume main stack. adr-0007 requires a dedicated bucket for each stack, so this is not shared with any other stack.
resource "aws_s3_bucket" "tf_state" {
  bucket = "aws-resume-tfstate-${local.account_id}"  
 
  lifecycle {
    prevent_destroy = true
  }
}

# versioning enabled on purpose (ADR-0007, overview §4.5): state is critical, and versioning protects against accidental deletion or overwrites.
resource "aws_s3_bucket_versioning" "s3_state_versioning" {
  bucket = aws_s3_bucket.tf_state.id
  versioning_configuration {
    status = "Enabled"
  }
}

# encryption enabled on purpose (ADR-0007, overview §4.5): state is critical, and encryption protects against accidental disclosure.
# SSE-S3 on purpose (ADR-0007, overview §4.5): a customer-managed key costs
# $1/month, state holds no secrets, and the plan role is denied kms:Decrypt (ADR-0008).
#tfsec:ignore:aws-s3-encryption-customer-key
resource "aws_s3_bucket_server_side_encryption_configuration" "s3_state_encryption" {
  bucket = aws_s3_bucket.tf_state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Public access block enabled on purpose (ADR-0007, overview §4.5): state is critical, and public access block protects against accidental disclosure.

resource "aws_s3_bucket_public_access_block" "s3_state_public_access_block" {
  bucket = aws_s3_bucket.tf_state.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ownership controls enabled on purpose (ADR-0007, overview §4.5): state is critical, and ownership controls protects against accidental disclosure.
resource "aws_s3_bucket_ownership_controls" "s3_state_ownership_controls" {
  bucket = aws_s3_bucket.tf_state.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# Lifecycle configuration with two rules:
#         a) expire NONCURRENT versions after 90 days (current state is never
#            expired - only old versions);
#         b) abort incomplete multipart uploads after 7 days 
resource "aws_s3_bucket_lifecycle_configuration" "s3_state_lifecycle_noncurrent" {
  bucket = aws_s3_bucket.tf_state.id

  rule {
    id = "noncurrent-expiration"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 90
    }

    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "s3_state_lifecycle_multipart" {
  bucket = aws_s3_bucket.tf_state.id

  rule {
    id = "abort-incomplete-multipart-uploads"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }

    status = "Enabled"
  }
}


# TODO 7. Bucket policy that DENIES any request not using TLS. as per adr-0007, overview §4.5, this is a hardening measure to protect the state bucket from disclosure. The policy should deny any request that does not use secure transport (TLS).
#         (Restricting object access to only the CI roles - SEC-008 - comes
#         in step 2b, once those roles exist.)
data "aws_iam_policy_document" "s3_state_policy" {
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
      aws_s3_bucket.tf_state.arn,
      "${aws_s3_bucket.tf_state.arn}/*",
    ]
  }
}

resource "aws_s3_bucket_policy" "s3_state_policy_attachment" {
  bucket = aws_s3_bucket.tf_state.id
  policy = data.aws_iam_policy_document.s3_state_policy.json
}
# NOT wanted: a DynamoDB lock table. ADR-0007 uses S3-native locking
# (`use_lockfile = true` in the main stack's backend), which writes a
# `.tflock` object next to the state. DynamoDB locking is deprecated.
#
# When you're done: `terraform fmt && terraform validate` from this folder,
# then ask Claude to review before applying anything.
