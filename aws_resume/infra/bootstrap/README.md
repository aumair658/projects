# aws_resume bootstrap

The resources that have to exist before CI can run, and that CI must never
be able to change. Run by hand with admin SSO credentials, never from CI.
State lives in the state bucket it creates (key
`aws_resume/bootstrap/terraform.tfstate`). Design: ADR-0007 (state, budget), ADR-0002 (tags),
ADR-0010 (billing alarm). Everything here is named `aws-resume-bootstrap-*`
or `aws-resume-tfstate-*`.

## What it creates (so far)

| File | Resources |
|---|---|
| `guardrails.tf` | $5/month budget (50/80/100% actual, 100% forecast), `EstimatedCharges` > $10 alarm → SNS email, `Project` cost allocation tag (second apply), Resource Group of everything tagged `Project=aws-resume` |
| `state.tf` | Remote-state bucket for the main stack |
| `audit.tf` | Multi-region CloudTrail trail (management events, log file validation) + its log bucket (logs can't be deleted through the API), IAM Access Analyzer |
| `ci_roles.tf` + `policies/` | `aws-resume-boundary` and the `/aws-resume-ci/` plan and apply roles (OIDC trust pinned to PRs / the `aws-resume-prod-infra` environment). Policies are JSON templates so the escalation tests can simulate the PR's version |
| `security_alerts.tf` | SNS email topic + EventBridge rules: trail tampering, IAM/OIDC changes, budget changes, edge guard (new distributions/web ACLs, Lambda permission/concurrency changes), root sign-in |

Coming next: escalation tests (2b-ii). Deploy roles arrive with their resources (Phase 3/4).

**After applying `security_alerts.tf`:** confirm the second subscription
email (security alerts are a separate topic from billing alerts).

## One-time manual steps

1. **Billing alerts:** Billing console → Billing preferences → Alert
   preferences → turn on **Receive CloudWatch billing alerts**. Without it the
   `EstimatedCharges` metric doesn't exist and the alarm stays in
   INSUFFICIENT_DATA.
2. **Confirm the email subscription** AWS sends after the first apply.

## Running it

```bash
aws sso login
cd aws_resume/infra/bootstrap
echo 'alert_email = "you@example.com"' > terraform.tfvars   # gitignored
terraform init
terraform plan
terraform apply
```

**Second apply (about a day later):** once the `Project` tag shows up in
billing data, run `terraform apply -var activate_cost_allocation_tag=true`
(or add it to `terraform.tfvars`).

**State and backups:** state is in S3 (`backend "s3"` in `versions.tf`), so
there's nothing to copy by hand: bucket versioning keeps every previous state
for 90 days, and `use_lockfile` stops two runs overlapping. CI roles must only
ever get the main stack's `aws_resume/prod/terraform.tfstate` key (2b), never this one.

**Rebuilding from scratch** (bucket gone, e.g. a new account): the backend
points at a bucket that doesn't exist yet, and any old state is meaningless
because the resources it describes are gone. So: comment out the `backend`
block → `terraform init && terraform apply` (local state creates the bucket)
→ uncomment it → `terraform init -migrate-state`.

