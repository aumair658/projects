# -----------------------------------------------------------------------------
# Security alerts (SEC-007, ADR-0009 §3a). EventBridge watches the CloudTrail
# management events on the default bus and emails on the ones that should
# never happen quietly.
#
# Only works in us-east-1: IAM, CloudFront and root sign-in events are global
# and are delivered to EventBridge there. Rules on AWS service events cost
# nothing; SNS email is free up to 1,000/month.
# -----------------------------------------------------------------------------

# Unencrypted for the same reason as the billing topic: EventBridge can't
# publish to a topic encrypted with the AWS-managed aws/sns key.
#tfsec:ignore:aws-sns-enable-topic-encryption
resource "aws_sns_topic" "security_alerts" {
  #checkov:skip=CKV_AWS_26:EventBridge can't use the aws/sns key; a CMK isn't worth $1/month here
  name = "${local.bootstrap_prefix}-security-alerts"
}

resource "aws_sns_topic_subscription" "security_alerts_email" {
  topic_arn = aws_sns_topic.security_alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# Without this, EventBridge isn't allowed to publish to the topic. Pinned to
# rules in this account named aws-resume-bootstrap-* (confused-deputy guard).
data "aws_iam_policy_document" "security_alerts_topic" {
  statement {
    sid     = "AllowBootstrapEventBridgeRules"
    effect  = "Allow"
    actions = ["sns:Publish"]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    resources = [aws_sns_topic.security_alerts.arn]

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:events:${var.aws_region}:${local.account_id}:rule/${local.bootstrap_prefix}-*"]
    }
  }
}

resource "aws_sns_topic_policy" "security_alerts" {
  arn    = aws_sns_topic.security_alerts.arn
  policy = data.aws_iam_policy_document.security_alerts_topic.json
}

# One rule per concern. Each pattern matches CloudTrail "AWS API Call"
# events by source service and API name.
locals {
  api_call = "AWS API Call via CloudTrail"

  security_rules = {
    # Someone weakening or switching off the audit trail itself.
    "trail-tampering" = {
      description = "CloudTrail stopped, deleted or reconfigured"
      pattern = {
        "detail-type" = [local.api_call]
        source        = ["aws.cloudtrail"]
        detail = {
          eventName = ["StopLogging", "DeleteTrail", "UpdateTrail", "PutEventSelectors", "PutInsightSelectors"]
        }
      }
    }

    # New long-lived credentials, policy changes and trust changes. Covers
    # the escalation paths from SEC-003 (CreatePolicyVersion,
    # UpdateAssumeRolePolicy, boundary removal) and OIDC provider changes.
    "iam-changes" = {
      description = "IAM users, keys, policies, trust or OIDC providers changed"
      pattern = {
        "detail-type" = [local.api_call]
        source        = ["aws.iam"]
        detail = {
          eventName = [
            "CreateUser", "CreateAccessKey", "CreateLoginProfile",
            "AttachUserPolicy", "PutUserPolicy",
            "AttachRolePolicy", "PutRolePolicy", "UpdateAssumeRolePolicy",
            "DeleteRolePermissionsBoundary", "PutRolePermissionsBoundary",
            "CreatePolicyVersion", "SetDefaultPolicyVersion",
            "CreateOpenIDConnectProvider", "DeleteOpenIDConnectProvider",
            "UpdateOpenIDConnectProviderThumbprint", "AddClientIDToOpenIDConnectProvider",
          ]
        }
      }
    }

    # The cost guardrails being removed.
    "budget-changed" = {
      description = "An AWS Budget was deleted or changed"
      pattern = {
        "detail-type" = [local.api_call]
        source        = ["aws.budgets"]
        detail = {
          eventName = ["DeleteBudget", "UpdateBudget"]
        }
      }
    }

    # ADR-0009 §3a edge guard (SEC-012): things that could reopen an
    # uncapped bill. Detection for what IAM can't fully prevent. Lambda API
    # names carry a version suffix (e.g. AddPermission20150331v2), hence
    # the prefix matches.
    "edge-guard" = {
      description = "New CloudFront distribution or WAF web ACL, or Lambda permission/concurrency change"
      pattern = {
        "detail-type" = [local.api_call]
        source        = ["aws.cloudfront", "aws.wafv2", "aws.lambda"]
        detail = {
          eventName = [
            "CreateDistribution", "CreateDistributionWithTags", "CopyDistribution",
            "CreateWebACL",
            { prefix = "AddPermission" },
            { prefix = "PutFunctionConcurrency" },
            { prefix = "DeleteFunctionConcurrency" },
          ]
        }
      }
    }
  }
}

resource "aws_cloudwatch_event_rule" "security" {
  for_each = local.security_rules

  name          = "${local.bootstrap_prefix}-${each.key}"
  description   = each.value.description
  event_pattern = jsonencode(each.value.pattern)
}

resource "aws_cloudwatch_event_target" "security" {
  for_each = aws_cloudwatch_event_rule.security

  rule      = each.value.name
  target_id = "email"
  arn       = aws_sns_topic.security_alerts.arn
}

# -----------------------------------------------------------------------------
# Root sign-in alert - YOUR PART (small exercise)
# -----------------------------------------------------------------------------
#
# Root should almost never sign in now (SSO is the daily login), so any root
# console sign-in deserves an email.
#
# TODO 5. Write an aws_cloudwatch_event_rule named
#         "${local.bootstrap_prefix}-root-signin" with an event_pattern (use
#         jsonencode like above) that matches:
#           - detail-type "AWS Console Sign In via CloudTrail"
#           - detail.userIdentity.type "Root"
#         and an aws_cloudwatch_event_target sending it to
#         aws_sns_topic.security_alerts.
resource "aws_cloudwatch_event_rule" "root_signin" {
  name          = "${local.bootstrap_prefix}-root-signin"
  description   = "Alert on root console sign-in"
  event_pattern = jsonencode({
    "detail-type" = ["AWS Console Sign In via CloudTrail"]
    "detail" = {
      "userIdentity" = {
        "type" = ["Root"]
      }
    }
  })
}

resource "aws_cloudwatch_event_target" "root_signin" {
  rule      = aws_cloudwatch_event_rule.root_signin.name
  target_id = "email"
  arn       = aws_sns_topic.security_alerts.arn
}

#         Hint: compare with the patterns above - this one filters on
#         detail-type and a nested field instead of eventName. The name
#         must start with the bootstrap prefix, or the topic policy won't
#         let it publish. Why?
