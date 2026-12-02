# 0008. Plan role: custom read policy and PR plan hardening
Status: Proposed
Date: 2026-11-30 (amended 2026-12-01 for the
[ADR-0008–0010 security review](../../security/adr-0008-0010-review-2026-12-01.md):
SEC-015 lock-free PR plans, SEC-014 simulator permission)

Amends: ADR-0006 (plan role permissions, "start from `ReadOnlyAccess`"),
ADR-0007 (the claim that "only the two infra roles can read" state).
Addresses: security review finding SEC-002.

## Context

ADR-0006 lets any same-repo `pull_request` run assume `aws-resume-infra-plan`.
It accepted that risk because the role was "read-only", and it suggested
starting from the AWS-managed `ReadOnlyAccess` policy. The
[design security review](../../security/design-review-2026-10-28.md) (SEC-002)
showed two problems with that reasoning:

1. **`ReadOnlyAccess` can read secrets.** It includes `ssm:Get*` (so
   `GetParameter --with-decryption` on SecureStrings under the `aws/ssm`
   key), `s3:Get*` on every bucket, `lambda:Get*` (`GetFunction` returns a
   download link for the code) and `logs:Get*`. In this shared account that
   covers `tf_pr_bot`'s GitHub App private key, every Terraform state file,
   and logs containing viewer IPs.
2. **"Any same-repo PR" means any code.** The `pull_request` OIDC subject is
   issued to every job in every workflow of the PR, including a workflow
   file the PR itself adds. Even in the real plan job, `terraform init/plan`
   runs code the PR controls: `data "external"` programs, `data "http"`
   calls, module sources fetched from arbitrary URLs, and provider binaries
   chosen by a modified `.terraform.lock.hcl`.

Fork PRs do not get OIDC tokens, so outsiders are not the threat. The threat
is anyone or anything that can push a branch: a leaked PAT, a compromised AI
agent session, or a malicious dependency.

**Owner decision (2026-11-30): Option A below.** PR plans keep AWS
credentials and a real plan comment.

## Options considered

### A. Custom allow-list read policy + explicit denies + workflow guards (PR plans keep credentials)
- **Pros:** The plan role can read only the configuration of this stack's
  resources and this stack's state. Even a fully malicious PR then learns
  nothing that isn't already in the public repo, apart from resource IDs and
  config in state. PR reviewers still see a real `terraform plan` with
  refreshed values, which is the main learning and review value of the
  pipeline. Explicit denies survive future mistakes in the allow-list.
- **Cons:** The allow-list takes a few iterations to get right (the AWS
  provider calls more `Get*`/`Describe*` APIs during refresh than you'd
  guess). It's still a credential handed to PR-controlled code: the IAM
  policy, not the workflow, is what limits the damage. The workflow guards
  are bypassable by a PR that edits the workflow file.
- **Rough cost:** $0.

### B. No AWS credentials in PR runs (validate + scanners only); real plan only in a `main`-only flow
- **Pros:** Strongest option. Nothing in a PR run can touch AWS. Closes this
  finding completely.
- **Cons:** PR reviewers lose the plan diff, so you only see what changes
  after merge (in the SEC-006 plan-artifact job, before the approval).
  Mistakes are found later. Less useful as a learning tool.
- **Rough cost:** $0.

### C. Keep credentials, but run PR plans with `-refresh=false`
- **Pros:** Fewer read API calls, so a smaller allow-list.
- **Cons:** Doesn't reduce risk much. The role still exists for PR runs,
  providers and data sources still execute, and state must still be read.
  The plan can also be misleading because it ignores drift.
- **Rough cost:** $0.

### D. Keep `ReadOnlyAccess` and add explicit denies for the known secret paths
- **Pros:** Quick. No iteration on missing permissions.
- **Cons:** A deny-list fails open. Every new AWS service or sibling project
  adds readable data that nobody denied. It would also grant reads on every
  other service in the account. Hard to defend in an interview.
- **Rough cost:** $0.

## Decision

**Option A.** Three parts: an IAM allow-list, explicit denies, and
defence-in-depth checks in the workflow.

### 1. Plan role permissions (allow-list)

The role is created in bootstrap (ADR-0007) at
`arn:aws:iam::<acct>:role/aws-resume-ci/aws-resume-infra-plan` (IAM path from
ADR-0009). Its trust policy is unchanged from ADR-0006 (`pull_request` sub,
`aud` check, `StringEquals`). **No AWS-managed policy is attached.** One
inline policy allows:

| Service | Actions (read only) | Resources |
|---|---|---|
| S3: state | `s3:ListBucket` (with an `s3:prefix` condition on the state key), `s3:GetObject` | state bucket; `aws_resume/prod/terraform.tfstate` only |
| S3: lock | **None** (SEC-015, owner decision 2026-12-01). PR plans run `terraform plan -lock=false`, so the role never touches the `.tflock` key | — |
| S3: bucket config | Named bucket-level reads only: `s3:GetBucketPolicy`, `GetBucketAcl`, `GetBucketCORS`, `GetBucketWebsite`, `GetBucketVersioning`, `GetBucketLogging`, `GetBucketTagging`, `GetBucketOwnershipControls`, `GetBucketPublicAccessBlock`, `GetBucketObjectLockConfiguration`, `GetBucketRequestPayment`, `GetAccelerateConfiguration`, `GetEncryptionConfiguration`, `GetLifecycleConfiguration`, `GetReplicationConfiguration`, `ListBucket` | `arn:aws:s3:::aws-resume-*` |
| CloudFront | `cloudfront:Get*`, `cloudfront:List*`, `cloudfront:DescribeFunction` | `*` (config only, no data; includes OACs and both CloudFront Functions, security headers and path allow-list, ADR-0010) |
| WAF (ADR-0010) | `wafv2:GetWebACL`, `wafv2:ListTagsForResource`, `wafv2:GetWebACLForResource` | `arn:aws:wafv2:us-east-1:<acct>:global/webacl/aws-resume-*/*` (`GetWebACLForResource` on the distribution) |
| Lambda | `GetFunction`, `GetFunctionConfiguration`, `GetPolicy`, `GetAlias`, `ListAliases`, `ListVersionsByFunction`, `GetFunctionConcurrency`, `GetFunctionCodeSigningConfig`, `GetFunctionUrlConfig`, `ListTags` | `function:aws-resume-*` only |
| DynamoDB | `DescribeTable`, `DescribeContinuousBackups`, `DescribeTimeToLive`, `ListTagsOfResource` | `table/aws-resume-*` |
| Route 53 | `route53:Get*`, `route53:List*` | the hosted zone ID; `ListHostedZones*` on `*` |
| ACM | `DescribeCertificate`, `ListCertificates`, `ListTagsForCertificate`, `GetCertificate` | `*` (public certs only; no private keys are exposed) |
| IAM | `GetRole`, `GetRolePolicy`, `ListRolePolicies`, `ListAttachedRolePolicies`, `ListRoleTags` | `role/aws-resume-app/*` |
| IAM (tests) | `iam:SimulateCustomPolicy` (SEC-014: tests the PR's policy JSON; needs no resource access); `iam:SimulatePrincipalPolicy`, `iam:GetContextKeysForPrincipalPolicy` | `*` for `SimulateCustomPolicy`; `role/aws-resume-ci/*`, `role/aws-resume-app/*` for the other two (ADR-0009 §6 escalation tests) |
| CloudWatch Logs | `DescribeLogGroups`, `ListTagsForResource`, `ListTagsLogGroup`, `DescribeResourcePolicies`, `DescribeMetricFilters`, plus the log-delivery reads needed for CloudFront logging v2 (`GetDelivery*`, `DescribeDeliver*`) | `*` (no log contents) |
| SNS, CloudWatch | `sns:GetTopicAttributes`, `sns:ListTagsForResource`, `sns:GetSubscriptionAttributes`, `sns:ListSubscriptionsByTopic`; `cloudwatch:DescribeAlarms`, `cloudwatch:ListTagsForResource` | `aws-resume-*` topics/alarms |

Two details in this table are worth being able to explain:

- **Why not `s3:Get*` on `arn:aws:s3:::aws-resume-*`?** IAM wildcards match
  across `/`, so that pattern also matches every *object* in every
  `aws-resume-*` bucket. `s3:Get*` would then include `GetObject` on the CF
  log bucket and the site bucket. That's why the bucket-level actions are
  listed by name.
- **Why is `lambda:GetFunction` allowed after all?** The review suggested
  avoiding it because it returns a code download link. The AWS provider uses
  `GetFunction` to refresh `aws_lambda_function`, so denying it breaks the
  plan. It's scoped to `function:aws-resume-*`. That code is already public
  in this repo and holds no secrets (only `TABLE_NAME` as an environment
  variable). Sibling functions stay unreadable.

Expect AccessDenied errors on the first few PR plans. Each error names the
missing action. Add it to the bootstrap policy and re-run the bootstrap. Once
the CloudTrail trail exists (SEC-007), IAM Access Analyzer's policy
generation can produce the read set from the apply role's real activity.

### 2. Explicit denies on the plan role

These apply even if a future edit widens the allow-list:

| Deny | Resource | Why |
|---|---|---|
| `ssm:GetParameter*`, `secretsmanager:GetSecretValue`, `secretsmanager:BatchGetSecretValue`, `kms:Decrypt`, `kms:GenerateDataKey*` | `*` | Secrets in any project |
| `s3:GetObject*` | `NotResource`: the state key | Other projects' state, CF logs (viewer IPs), site objects |
| `s3:PutObject*`, `s3:DeleteObject*`, `s3:RestoreObject`, `s3:PutObjectTagging`, `s3:PutObjectAcl` | `*` (no exception, including the `.tflock` key) | The plan role never writes **anything** in S3, neither state nor the lock (SEC-015). A PR workflow can't plant a permanent lock or delete the lock under a running apply |
| `logs:GetLogEvents`, `FilterLogEvents`, `StartQuery`, `GetQueryResults`, `StartLiveTail`, `GetLogRecord`, `Unmask` | `*` | Log contents (IPs, tokens other projects might log) |
| `lambda:GetFunction`, `lambda:GetLayerVersion` | `NotResource`: `function:aws-resume-*` | Sibling code and download links |
| `apigateway:GET` | `/apikeys`, `/apikeys/*` | REST API key values in other projects (kept as a guard although the stack no longer uses API Gateway, ADR-0010) |
| `acm:ExportCertificate` | `*` | Private keys (only exportable certs, but deny anyway) |
| `dynamodb:GetItem`, `Query`, `Scan`, `BatchGetItem`, `ExportTableToPointInTime` | `*` | The plan role reads config, never data |

### 3. Workflow defence in depth

These run in the infra pipeline's PR flow. They catch an accidental or naive
change in the real plan job. They do **not** stop a PR that edits the
workflow file or adds a new workflow, because `pull_request` runs the PR's
own workflow files. Sections 1 and 2 above are the real control.

1. **`terraform init -lockfile=readonly`.** Init verifies provider checksums
   against the committed `.terraform.lock.hcl` and refuses to change it.
   This alone isn't enough: if the PR edits the lock file itself, init
   trusts the edited file. Hence check 2.
2. **A `tf-supply-chain-guard` job** runs **before** the plan job (the plan
   job `needs:` it). It has **no AWS credentials** and no `id-token`
   permission. It fails if the PR (diff against the base branch):
   - changes any `aws_resume/infra/**/.terraform.lock.hcl`
   - adds or changes a `data "external"` or `data "http"` block, or a
     `required_providers` entry for `hashicorp/external` or `hashicorp/http`
   - adds a module `source` that is not a local path (`./`, `../`) or a
     Terraform Registry address with an exact `version` pin (blocks `git::`,
     `github.com/…`, `https://…`, `s3::`, `gcs::` and similar)
   - after a credential-free `terraform init -backend=false`, any downloaded
     module under `.terraform/modules/` contains `data "external"` or
     `data "http"`. The lock file pins providers only, not module code, so
     registry modules need this scan.
3. **Override label.** The guard passes if the PR has the label
   `tf-deps-reviewed`. The workflow triggers on `labeled`/`unlabeled` as well
   as the usual PR events, so adding the label re-runs the guard. This
   label is a deliberate acknowledgement ("I've read this provider/module
   change"), not an access control: anyone who can push a branch can also
   add a label.
4. **`terraform plan -lock=false` on PR plans** (SEC-015, owner decision
   2026-12-01). A PR plan never writes state, so the lock protects nothing
   there, and the role has no S3 write permission at all (§2). Unlike checks
   1–3, this one is backed by IAM: a PR workflow that drops the flag just
   gets AccessDenied on the lock. The main-branch flow (SEC-006 main-only
   plan identity and the apply role) keeps normal locking; that identity is a
   separate role with its own `.tflock` grant, not this one.

The plan comment stays. The repo is public, so the plan output is public too.
That's acceptable because state holds no secrets (ADR-0007), and the read
policy above defines the most a plan could ever reveal.

## Consequences

- **Security:** A malicious PR that assumes the plan role can read this
  stack's configuration and state, and nothing else: no SSM/Secrets Manager
  values, no other project's state, no log contents, no sibling code. That
  makes ADR-0006's "acceptable because it is read-only" true for the first
  time. ADR-0007's claim that "only the two infra roles can read" state is
  now true *for aws_resume's own roles*. It stays only partly true
  account-wide until the state bucket policy denies other principals
  (SEC-008, tracked in PLAN.md). Residual risk: PR-controlled code still
  runs with these credentials and can leak stack config and state. It can
  no longer write or delete the state lock (SEC-015), so it can't block or
  race an apply. Option B would remove that, and stays available if the owner changes their
  mind.
- **Bootstrap:** The plan role's policy lives in bootstrap Terraform and
  changes only by a manual bootstrap run. Expect several runs while the
  allow-list settles.
- **Infra pipeline:** gets a new credential-free `tf-supply-chain-guard` job
  that gates the plan job, `-lockfile=readonly` on every `init`,
  `-lock=false` on every PR `plan`, and `labeled`/`unlabeled` PR triggers. Provider upgrades become deliberate
  two-step PRs: update the lock file locally with
  `terraform providers lock -platform=linux_amd64 -platform=darwin_arm64`,
  then open the PR with the `tf-deps-reviewed` label.
- **Backend/frontend pipelines:** unaffected. They never use the plan role.
- **Cost:** $0.

Sources: [ReadOnlyAccess policy](https://docs.aws.amazon.com/aws-managed-policy/latest/reference/ReadOnlyAccess.html);
[Terraform `init` `-lockfile=readonly`](https://developer.hashicorp.com/terraform/cli/commands/init);
[Terraform dependency lock file (providers only, not modules)](https://developer.hashicorp.com/terraform/language/files/dependency-lock);
[Terraform S3 backend permissions with `use_lockfile`](https://developer.hashicorp.com/terraform/language/backend/s3#permissions-required).
