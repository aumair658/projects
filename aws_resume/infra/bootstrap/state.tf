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
# TODO 1. Bucket: resource name `tf_state`, bucket name
#         "aws-resume-tfstate-${local.account_id}" (account ID makes it
#         globally unique). Add `lifecycle { prevent_destroy = true }`.
#         Question to answer in your PR: why prevent_destroy here, and what
#         would you have to do to delete it on purpose?
#
# TODO 2. Versioning: enabled. (Every state write keeps the previous version,
#         so a corrupted or bad state can be rolled back.)
#
# TODO 3. Default encryption: SSE-S3 (`sse_algorithm = "AES256"`). Not KMS -
#         see overview.md §4.5 for why no customer-managed key.
#
# TODO 4. Public access block: all four flags true.
#
# TODO 5. Object ownership: `BucketOwnerEnforced` (aws_s3_bucket_ownership_controls).
#         This turns ACLs off entirely, so access is decided only by policies.
#
# TODO 6. Lifecycle configuration with two rules:
#         a) expire NONCURRENT versions after 90 days (current state is never
#            expired - only old versions);
#         b) abort incomplete multipart uploads after 7 days.
#         Hint: each rule needs `filter {}` (an empty filter = whole bucket)
#         and `status = "Enabled"`.
#
# TODO 7. Bucket policy that DENIES any request not using TLS:
#         Effect Deny, Principal "*", Action "s3:*", Resource = the bucket ARN
#         AND "<bucket ARN>/*", Condition Bool aws:SecureTransport = "false".
#         Write it with a `data "aws_iam_policy_document"` and attach with
#         `aws_s3_bucket_policy`.
#         (Restricting object access to only the CI roles - SEC-008 - comes
#         in step 2b, once those roles exist.)
#
# NOT wanted: a DynamoDB lock table. ADR-0007 uses S3-native locking
# (`use_lockfile = true` in the main stack's backend), which writes a
# `.tflock` object next to the state. DynamoDB locking is deprecated.
#
# When you're done: `terraform fmt && terraform validate` from this folder,
# then ask Claude to review before applying anything.
