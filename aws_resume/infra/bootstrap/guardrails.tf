# -----------------------------------------------------------------------------
# Cost guardrails. Created first, so they exist before anything can spend.
# -----------------------------------------------------------------------------

# AWS Budget (ADR-0007). Account-wide on purpose: a tag-filtered budget would
# miss anything that was created untagged, which is exactly the surprise
# spend a budget is meant to catch.
resource "aws_budgets_budget" "monthly" {
  name         = "${local.bootstrap_prefix}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  dynamic "notification" {
    for_each = [50, 80, 100]
    content {
      comparison_operator        = "GREATER_THAN"
      notification_type          = "ACTUAL"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      subscriber_email_addresses = [var.alert_email]
    }
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    notification_type          = "FORECASTED"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    subscriber_email_addresses = [var.alert_email]
  }
}

# Billing alarm (ADR-0010 backstop). Budgets refresh up to 3x a day; the
# EstimatedCharges metric updates every few hours, so this usually fires
# sooner. Requires "Receive CloudWatch billing alerts" to be turned on once
# in the Billing console (see README.md) - there's no API for it.
#
# Unencrypted on purpose: CloudWatch alarms can't publish to a topic
# encrypted with the AWS-managed aws/sns key (its key policy doesn't allow
# the CloudWatch service), and a customer-managed key costs $1/month for a
# topic that only carries "your bill is over $10".
#tfsec:ignore:aws-sns-enable-topic-encryption
resource "aws_sns_topic" "billing_alerts" {
  #checkov:skip=CKV_AWS_26:CloudWatch alarms can't use the aws/sns key; a CMK isn't worth $1/month here
  name = "${local.bootstrap_prefix}-billing-alerts"
}

# You must click the confirmation link in the email AWS sends after apply.
# Until then the subscription is "PendingConfirmation" and alerts go nowhere.
resource "aws_sns_topic_subscription" "billing_alerts_email" {
  topic_arn = aws_sns_topic.billing_alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_cloudwatch_metric_alarm" "billing" {
  alarm_name          = "${local.bootstrap_prefix}-billing"
  alarm_description   = "Account-wide estimated charges above ${var.billing_alarm_threshold_usd} USD this month. Check Cost Explorer (filter Project=aws-resume) and the abuse runbook."
  namespace           = "AWS/Billing"
  metric_name         = "EstimatedCharges"
  dimensions          = { Currency = "USD" }
  statistic           = "Maximum"
  period              = 21600 # 6h; the metric only updates a few times a day
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = var.billing_alarm_threshold_usd
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.billing_alerts.arn]
}

# Lets Cost Explorer and budgets filter on Project=aws-resume (ADR-0002).
# See var.activate_cost_allocation_tag for why it's off on the first apply.
resource "aws_ce_cost_allocation_tag" "project" {
  count   = var.activate_cost_allocation_tag ? 1 : 0
  tag_key = "Project"
  status  = "Active"
}

# One place in the console to see every aws-resume resource (ADR-0002).
resource "aws_resourcegroups_group" "project" {
  # Resource Groups rejects names starting with "aws" (reserved prefix), so
  # this one resource can't follow the aws-resume-* convention. The "rg-"
  # name still matches ADR-0009's *aws-resume-bootstrap-* deny pattern.
  name        = "rg-${local.bootstrap_prefix}-all"
  description = "Every resource tagged Project aws-resume"

  resource_query {
    query = jsonencode({
      ResourceTypeFilters = ["AWS::AllSupported"]
      TagFilters = [{
        Key    = "Project"
        Values = ["aws-resume"]
      }]
    })
  }
}
