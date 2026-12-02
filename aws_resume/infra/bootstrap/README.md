# aws_resume bootstrap

The resources that have to exist before CI can run, and that CI must never
be able to change. Run by hand with admin SSO credentials, never from CI.
Local state, gitignored. Design: ADR-0007 (state, budget), ADR-0002 (tags),
ADR-0010 (billing alarm). Everything here is named `aws-resume-bootstrap-*`
or `aws-resume-tfstate-*`.

## What it creates (so far)

| File | Resources |
|---|---|
| `guardrails.tf` | $5/month budget (50/80/100% actual, 100% forecast), `EstimatedCharges` > $10 alarm → SNS email, `Project` cost allocation tag (second apply), Resource Group of everything tagged `Project=aws-resume` |
| `state.tf` | Remote-state bucket for the main stack |

Coming in later steps: CloudTrail + security alerts (2a-ii), the CI roles,
permissions boundary and escalation tests (2b).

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

**Keep the state file safe:** `terraform.tfstate` here is the only record of
these resources. Back it up somewhere outside the repo (e.g. a private
location you control) after each apply.
