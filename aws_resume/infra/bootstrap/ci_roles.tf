# -----------------------------------------------------------------------------
# CI roles (2b-i). ADR-0006 (trust), ADR-0008 (plan role), ADR-0009 (paths,
# boundary, apply-role guards).
#
# Policies live as JSON templates in policies/ instead of HCL so the
# escalation tests (2b-ii) can render the PR's version and run
# `aws iam simulate-custom-policy` on it before anything is applied.
# Templates only use plain ${name} placeholders (no %{ } directives), so a
# Python script can render them too.
#
# Deploy roles (backend-deploy, frontend-deploy) come with the resources
# they're pinned to (Phase 3/4). The apply role's service allows (CloudFront,
# Lambda, DynamoDB, ...) are added as those resources are written: the empty
# main stack in 2d only needs state access.
# -----------------------------------------------------------------------------

# Shared with sibling projects, so it's looked up, never managed here
# (SEC-010: owned outside aws_resume).
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

locals {
  ci_path = "/aws-resume-ci/"

  # Immutable owner/repo IDs (SEC-001): a renamed or re-created repo with the
  # same name can't match.
  gh_sub_prefix = "repo:aumair658@58346411/projects@1337327941"

  # The main stack's state (ADR-0008). Bootstrap's own key is NOT here on
  # purpose: CI never gets it.
  main_state_key = "aws_resume/prod/terraform.tfstate"

  # Values every policy template can use.
  policy_vars = {
    account_id   = local.account_id
    region       = var.aws_region
    state_bucket = aws_s3_bucket.tf_state.id
    state_key    = local.main_state_key
    boundary_arn = "arn:aws:iam::${local.account_id}:policy/aws-resume-ci/aws-resume-boundary"
    # Built, not read from the data source, so the tests can render it too.
    oidc_provider_arn = "arn:aws:iam::${local.account_id}:oidc-provider/token.actions.githubusercontent.com"
  }

  # jsondecode -> jsonencode: fails the plan on invalid JSON and strips
  # whitespace (IAM's size limits count characters).
  policy = {
    for name in ["boundary", "infra-plan", "infra-apply-iam", "infra-apply-guards", "infra-apply-state"] :
    name => jsonencode(jsondecode(templatefile("${path.module}/policies/${name}.json.tftpl", local.policy_vars)))
  }
}

# -----------------------------------------------------------------------------
# Permissions boundary: the ceiling for every app role the apply role creates.
# -----------------------------------------------------------------------------
resource "aws_iam_policy" "boundary" {
  name        = "aws-resume-boundary"
  path        = local.ci_path
  description = "Ceiling for aws-resume app roles (ADR-0009 section 5)"
  policy      = local.policy["boundary"]
}

# -----------------------------------------------------------------------------
# Trust policies. StringEquals on both claims (never StringLike), so only the
# exact sub can assume each role.
# -----------------------------------------------------------------------------
data "aws_iam_policy_document" "trust_infra_plan" {
  statement {
    sid     = "GitHubPullRequests"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${local.gh_sub_prefix}:pull_request"]
    }
  }
}

data "aws_iam_policy_document" "trust_infra_apply" {
  statement {
    sid     = "GitHubInfraEnvironment"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Only jobs running in the aws-resume-prod-infra environment, which has a
    # required reviewer and only allows main (set up in 2c).
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${local.gh_sub_prefix}:environment:aws-resume-prod-infra"]
    }
  }
}

# -----------------------------------------------------------------------------
# Plan role: read-only, used by PR plans (ADR-0008).
# -----------------------------------------------------------------------------
resource "aws_iam_role" "infra_plan" {
  name                 = "aws-resume-infra-plan"
  path                 = local.ci_path
  description          = "PR terraform plan for aws_resume (read-only, ADR-0008)"
  assume_role_policy   = data.aws_iam_policy_document.trust_infra_plan.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "infra_plan" {
  name   = "aws-resume-infra-plan"
  role   = aws_iam_role.infra_plan.id
  policy = local.policy["infra-plan"]
}

# -----------------------------------------------------------------------------
# Apply role: main-branch plan + apply behind the environment approval.
# Three inline policies, one per concern, so each is easy to review. IAM's
# limit is 10,240 characters across ALL inline policies on a role.
# -----------------------------------------------------------------------------
resource "aws_iam_role" "infra_apply" {
  name                 = "aws-resume-infra-apply"
  path                 = local.ci_path
  description          = "Main-branch terraform apply for aws_resume (ADR-0009)"
  assume_role_policy   = data.aws_iam_policy_document.trust_infra_apply.json
  max_session_duration = 3600
}

# What it may do in IAM: app roles only, always with the boundary (§2).
resource "aws_iam_role_policy" "infra_apply_iam" {
  name   = "aws-resume-infra-apply-iam"
  role   = aws_iam_role.infra_apply.id
  policy = local.policy["infra-apply-iam"]
}

# Explicit denies that win over any allow, now or added later (§3).
resource "aws_iam_role_policy" "infra_apply_guards" {
  name   = "aws-resume-infra-apply-guards"
  role   = aws_iam_role.infra_apply.id
  policy = local.policy["infra-apply-guards"]
}

# -----------------------------------------------------------------------------
# YOUR PART: state access for the apply role.
# -----------------------------------------------------------------------------
# Write policies/infra-apply-state.json.tftpl (it's an empty skeleton now, so
# the plan fails until you fill it in). This is your PR #31 Q2 answer turned
# into IAM. Use the template placeholders ${state_bucket} and ${state_key}.
#
# Three statements:
#
#   a) "StateObjectReadWrite" - Allow s3:GetObject, s3:PutObject on the main
#      state key only. (ARN of an object: arn:aws:s3:::<bucket>/<key>)
#
#   b) "StateLock" - Allow s3:GetObject, s3:PutObject, s3:DeleteObject on the
#      lock file. With use_lockfile, Terraform's lock is "<state key>.tflock".
#
#   c) "StateList" - Allow s3:ListBucket on the BUCKET ARN (not an object
#      ARN), with a condition so it can only list the state key's path:
#      StringLike "s3:prefix" = ["${state_key}*"]. Hint: think about why
#      ListBucket uses the bucket ARN while a) and b) use object ARNs.
#
#   d) "DenyOtherStateAndBucketConfig" - the ADR-0009 §3 S3 row. Deny with
#      "NotAction" (everything EXCEPT the 4 actions above) on the bucket ARN
#      AND all its objects. So the role can never change the bucket's policy,
#      versioning or lifecycle, or delete old state versions.
#      Then ask yourself: does d) on its own stop the role from reading
#      aws_resume/bootstrap/terraform.tfstate? (GetObject is in the
#      NotAction list...) If not, what does? Answer in the PR.
#
# Questions for the PR description:
#   1. Why does s3:ListBucket take the bucket ARN while GetObject takes an
#      object ARN?
#   2. The question at the end of d).
#   3. Why an explicit Deny in d) when the role has no Allow for, say,
#      s3:PutBucketPolicy anyway? (Hint: ADR-0009 §6, "explicitDeny".)
resource "aws_iam_role_policy" "infra_apply_state" {
  name   = "aws-resume-infra-apply-state"
  role   = aws_iam_role.infra_apply.id
  policy = local.policy["infra-apply-state"]
}
