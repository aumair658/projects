# Uncomment once you've written aws_s3_bucket.tf_state in state.tf - until
# then `terraform validate` would fail on the missing reference.
# output "state_bucket_name" {
#   description = "Goes into the main stack's backend block (ADR-0007)"
#   value       = aws_s3_bucket.tf_state.bucket
# }

output "billing_alerts_topic_arn" {
  description = "SNS topic for budget/billing alerts. Confirm the email subscription after the first apply."
  value       = aws_sns_topic.billing_alerts.arn
}
