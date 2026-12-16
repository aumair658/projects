# aws_resume: Architecture Overview

Status: **Accepted** (2026-10-28). See the [design security review](../security/design-review-2026-10-28.md) for required follow-ups
Date: 2026-10-23
Author: aws-resume-architect subagent

This document describes the proposed architecture for the AWS-hosted resume
site. The decisions behind it are recorded as ADRs in [`adr/`](adr/). They
were accepted by the owner on 2026-10-28. Anything below that rests on
an **assumption** about the owner's preferences is marked _(assumption)_ and
repeated under [Open questions](#open-questions).

---

## 1. Context and goals

The owner is building a personal resume website on AWS. The site matters,
but the bigger goal is to practise production-style AWS, Terraform and
DevSecOps work and be able to explain every part of it in an interview.

**Goals**

1. Serve a static resume site over HTTPS on a custom domain, with good
   performance worldwide.
2. Add a small dynamic backend, a **visitor counter** _(assumption: the only
   backend feature for v1)_. It exercises a Lambda Function URL behind
   CloudFront OAC, Lambda, DynamoDB and IAM (ADR-0010, proposed; originally
   API Gateway).
3. Define all infrastructure in Terraform. Changes reach AWS only through
   three GitHub Actions pipelines (infra, backend, frontend), each using its
   own least-privilege OIDC role.
4. Make security scanning (tfsec/checkov, Semgrep, gitleaks) a merge gate.
5. Stay at or near **$0–2/month**. Nothing should bill meaningfully while
   idle except DNS.
6. Make the whole stack reproducible: `destroy` and re-`apply` from code,
   with only the documented bootstrap steps done by hand.

**Non-goals (explicitly out of scope for v1)**

- No server-side rendering, CMS, or user accounts/auth on the site.
- No VPC, NAT gateway, EC2, containers or RDS. Nothing in the design needs a
  network you have to manage, and NAT alone would cost about $32/month while idle.
- No multi-region, multi-account or multi-environment (dev/stage/prod) setup.
  There is one environment, called `prod`. The [open questions](#open-questions)
  revisit a separate account.
- No unique-visitor deduplication (it would mean storing IPs or fingerprints,
  which are personal data).
- No *paid* WAF. The CloudFront flat-rate Free plan (ADR-0010, proposed)
  requires and bundles a WAF web ACL (5 rules) at $0; it holds only two
  rate-based rules. On pay-as-you-go a web ACL would cost at least $5/month.
- No custom observability stack. CloudWatch only.

---

## 2. Component diagram

### 2.1 Request flow (user → data store)

```mermaid
flowchart LR
    U[Visitor's browser] -->|DNS lookup| R53[Route 53<br/>hosted zone<br/>alias A/AAAA: apex, www, *.domain]
    U -->|HTTPS| CF[CloudFront distribution<br/>flat-rate Free plan<br/>ACM cert us-east-1<br/>CloudFront Functions: path+host allow-list, security headers]

    subgraph Edge
      WAF[AWS WAF web ACL<br/>per-IP rate rules] --- CF
    end

    CF -->|"default behaviour /*<br/>CachingOptimized<br/>OAC (SigV4, s3)"| S3[(S3 site bucket<br/>private, Block Public Access)]
    CF -->|"/api/* behaviour<br/>CachingDisabled, POST<br/>OAC (SigV4, lambda)"| FURL[Lambda Function URL<br/>AuthType AWS_IAM<br/>alias live]
    X[Direct caller, unsigned] -.->|"403 before invocation"| FURL
    FURL -->|invoke| L[Lambda<br/>visitor-counter<br/>Python<br/>reserved concurrency 2]
    L -->|"UpdateItem ADD count :1"| DDB[(DynamoDB table<br/>aws-resume-visitor-count)]
    L -->|logs| CWL[CloudWatch Logs<br/>14-day retention]
```

How a request travels:

1. The browser resolves `example.com` _(placeholder domain)_. Route 53 answers
   with an alias record pointing at the CloudFront distribution.
2. CloudFront terminates TLS using an ACM certificate. The certificate must
   live in `us-east-1` for CloudFront.
3. Static paths (`/*`) come from a **private** S3 bucket. CloudFront signs its
   requests with **Origin Access Control (OAC)**, and the bucket policy only
   accepts requests from this distribution.
4. `/api/*` is forwarded uncached to a **Lambda Function URL** with
   `AuthType = AWS_IAM`. CloudFront signs the request with a second OAC (origin
   type `lambda`), so anyone calling the URL directly gets a 403 before the
   function runs (ADR-0010, proposed). The browser sends `POST /api/visits`
   with an empty body and the fixed empty-body hash in `x-amz-content-sha256`,
   which OAC requires for POST. The site and the API share one origin, so
   there is no CORS to configure.
5. Lambda increments a counter atomically in DynamoDB and returns the new
   value.

### 2.2 CI/CD flow

```mermaid
flowchart TB
    Dev[Owner pushes branch / opens PR] --> GH[GitHub: aumair658/projects]

    GH -->|"aws_resume/infra/**"| PI[aws_resume-infra.yml]
    GH -->|"aws_resume/backend/**"| PB[aws_resume-backend.yml]
    GH -->|"aws_resume/frontend/**"| PF[aws_resume-frontend.yml]

    subgraph Shared gates on every PR
      GL[gitleaks]
    end
    GH --> GL

    PI -->|PR: fmt, validate,<br/>tfsec/checkov, plan comment| PLANROLE[[IAM role<br/>aws-resume-infra-plan<br/>read-only]]
    PI -->|merge to main +<br/>env approval| APPLYROLE[[IAM role<br/>aws-resume-infra-apply]]
    PB -->|merge to main +<br/>env approval| BEROLE[[IAM role<br/>aws-resume-backend-deploy]]
    PF -->|merge to main +<br/>env approval| FEROLE[[IAM role<br/>aws-resume-frontend-deploy]]

    OIDC{{GitHub OIDC provider<br/>token.actions.githubusercontent.com}}
    PLANROLE -.trusts.-> OIDC
    APPLYROLE -.trusts.-> OIDC
    BEROLE -.trusts.-> OIDC
    FEROLE -.trusts.-> OIDC

    APPLYROLE --> TF[Terraform apply<br/>all AWS resources]
    TF --> STATE[(S3 state bucket<br/>+ S3 native lockfile)]
    BEROLE --> LCODE[lambda:UpdateFunctionCode<br/>+ publish version / alias]
    FEROLE --> SYNC[s3 sync to site bucket<br/>+ CloudFront invalidation]
```

**Ownership boundary between pipelines** (this is a key design choice):

- The **infra** pipeline owns every AWS resource, including the Lambda
  *function* and the S3 *bucket*. It creates the function from a placeholder
  zip and tells Terraform to ignore later code changes
  (`lifecycle { ignore_changes = [filename, source_code_hash] }`).
- The **backend** pipeline only ships *code*. It updates the existing
  function's code, publishes a version and moves the `live` alias. It
  cannot create, delete or reconfigure anything.
- The **frontend** pipeline only ships *content*. It syncs files into the
  existing bucket and invalidates the existing distribution.

As a result, no pipeline's role can do another pipeline's job, and a
compromised backend or frontend workflow cannot change IAM, DNS or
infrastructure.

---

## 3. Component table

| # | Component | AWS service | Why it's there | Owning pipeline | ADR |
|---|---|---|---|---|---|
| 1 | Static site storage | S3 (private bucket, SSE-S3, versioning, Block Public Access) | Holds HTML/CSS/JS. Durable, cheap, no server | Bucket: **infra**. Objects: **frontend** | 0001 |
| 2 | CDN and TLS edge | CloudFront on the **flat-rate Free plan** (no overage charges) + two OACs (S3, Lambda) + managed cache/origin-request policies + **two CloudFront Functions** (viewer-request path/host allow-list `aws-resume-path-allowlist`; viewer-response security headers `aws-resume-security-headers`, since custom headers policies aren't in the Free plan) + mandatory WAF web ACL with two per-IP rate rules. Distribution and web ACL have `prevent_destroy` | HTTPS, caching, security headers, a single origin for site and API, keeps both origins private, caps the CloudFront bill | **infra** (invalidations: **frontend**; plan subscription: **manual `infra/edge-plan/` root**, admin-run) | 0001, 0010 (proposed) |
| 3 | TLS certificate | ACM (us-east-1, DNS-validated) for `<domain>` + `*.<domain>` | Free public cert for the custom domain and the wildcard alias. Auto-renews through its DNS validation record | **infra** | 0005, 0010 (proposed) |
| 4 | DNS | Route 53 hosted zone + alias A/AAAA (apex, `www`, wildcard `*.<domain>`) + CAA records. Aliases created only once the Free-plan subscription exists (`edge_plan_active`) | Resolves the domain to CloudFront. Alias queries to CloudFront are free; the wildcard turns random-subdomain (NXDOMAIN) floods into free alias answers | Zone records: **infra**. Domain purchase: **manual bootstrap** | 0005, 0010 (proposed) |
| 5 | API front door | Lambda Function URL (`AuthType = AWS_IAM`, on the `live` alias), reachable only via CloudFront OAC | HTTPS endpoint with no per-request charge; unsigned direct calls are rejected before invocation | **infra** | 0003, 0010 (proposed) |
| 6 | Compute | Lambda (Python, arm64, `live` alias, **reserved concurrency 2**) | Runs the counter logic. Costs nothing while idle. Concurrency caps the abuse bill and isolates it from sibling Lambdas | Function: **infra**. Code: **backend** | 0003, 0010 (proposed) |
| 7 | Data store | DynamoDB (provisioned 1 RCU / 1 WCU, PITR on, AWS-owned key) | Atomic counter. The capacity limit acts as a cost ceiling | **infra** | 0004 |
| 8 | Logs and alarms | CloudWatch Logs (14-day retention), CloudWatch alarms → SNS email | Debugging and alerting on 5xx and Lambda errors/throttles | **infra** | — |
| 9 | Spend guardrail | AWS Budgets (monthly $5 budget, alerts at 50/80/100%) | Catches cost surprises early | **manual bootstrap** (exists before anything else) | 0007 |
| 10 | CI identity | IAM OIDC provider + 4 IAM roles | Keyless, short-lived CI credentials, one role per pipeline (infra split into plan/apply) | **manual bootstrap** | 0006 |
| 11 | Terraform state | S3 state bucket (versioned, SSE, TLS-only) using S3 native locking | Shared state for CI. No DynamoDB lock table needed | **manual bootstrap** | 0007 |
| 12 | Billing backstop | CloudWatch billing alarm (`EstimatedCharges` > $10, account-wide) → its own `aws-resume-bootstrap-billing-alerts` SNS topic (email). No brake | Catches anything outside the capped request path | **manual bootstrap** | 0010 (proposed) |
| 13 | Edge-change guard | EventBridge rule `aws-resume-bootstrap-edge-guard` → `aws-resume-bootstrap-security-alerts` SNS topic (email) on CloudFront `CreateDistribution*`, WAF `CreateWebACL`, Lambda `AddPermission*`/`PutFunctionConcurrency*`/`DeleteFunctionConcurrency*` | Detects the cost-escalation changes IAM can't fully prevent; the apply role can't delete it | **manual bootstrap** | 0009 (proposed) |
| 14 | Flat-rate plan subscription | `aws_pricingplanmanager_subscription` (Free tier) in its own root `infra/edge-plan/`, state key `aws_resume/edge-plan/terraform.tfstate` | Puts the distribution and web ACL on the Free plan, out of CI's reach | **manual (admin)**, after the first main apply | 0010 (proposed) |

---

## 4. Security

### 4.1 Trust boundaries

| Boundary | What crosses it | Control |
|---|---|---|
| Internet → CloudFront | Anonymous HTTPS requests | TLS 1.2+ (`TLSv1.2_2021` minimum protocol policy), HTTP→HTTPS redirect, security headers (HSTS, CSP, Permissions-Policy, X-Content-Type-Options, X-Frame-Options, Referrer-Policy) set by a viewer-response CloudFront Function, WAF web ACL with per-IP rate rules, AWS Shield Standard (free, automatic) |
| CloudFront → S3 | Signed origin fetches | OAC (SigV4). Bucket policy allows `s3:GetObject` only for principal `cloudfront.amazonaws.com` with `AWS:SourceArn` = this distribution. Block Public Access is on (all four flags) |
| CloudFront → Lambda Function URL | Forwarded `/api/*` requests | OAC (SigV4, origin type `lambda`), HTTPS only. The URL uses `AuthType = AWS_IAM`, so unsigned direct calls get 403 before invocation. **The earlier `execute-api` direct-access gap is closed** (ADR-0010, proposed). The apply role can't switch the URL to `NONE` (ADR-0009) |
| Function URL → Lambda | Invocation | Resource policy on the `live` alias: `lambda:InvokeFunctionUrl` + `lambda:InvokeFunction` for `cloudfront.amazonaws.com` with `AWS:SourceArn` = this distribution only; the `InvokeFunction` statement also requires `lambda:InvokedViaFunctionUrl = true`. Reserved concurrency 2 (≈ 20 RPS cap). Every handler response, errors included, sets `Content-Type: application/json`, `nosniff`, `no-store` |
| Lambda → DynamoDB | Read/write | Execution role allows `dynamodb:UpdateItem` and `GetItem` on **one table ARN** only, plus write access to its own log group |
| GitHub → AWS | CI deployments | OIDC federation. No stored keys. Each role's trust policy is pinned to `repo:aumair658@58346411/projects@1337327941` **and** a specific GitHub Environment or event (ADR-0006) |
| Owner laptop → AWS | Bootstrap only | Admin credentials are used locally for the one-time bootstrap (state bucket, OIDC roles, budget, domain purchase), then put away. MFA on the account. No long-lived access keys after bootstrap (use SSO / `aws login` sessions) |

### 4.2 IAM roles per pipeline

All CI roles trust the account's existing GitHub OIDC provider. The
`tf_pr_reviewer` bootstrap already created it, and AWS allows only one per
URL, so aws_resume **looks it up with a data source rather than creating it**.

IAM paths act as namespaces (ADR-0009, proposed). CI roles and the
`aws-resume-boundary` policy live under `/aws-resume-ci/` (created by
bootstrap). Runtime roles live under `/aws-resume-app/` (created by the
infra apply role, always with the boundary, inline policies only). Role ARN
repo variables include the path.

| Role (ARN path) | Assumable when (`sub` claim) | Permissions (summary) |
|---|---|---|
| `aws-resume-ci/aws-resume-infra-plan` | `repo:aumair658@58346411/projects@1337327941:pull_request` | **Custom allow-list read policy, no `ReadOnlyAccess`** (ADR-0008, proposed): config reads on this stack's services only. `GetObject` on the state key. **No S3 writes at all**, not even the `.tflock` key: PR plans run with `-lock=false` (SEC-015). `iam:SimulateCustomPolicy` for the escalation tests. Explicit denies on SSM/Secrets Manager/KMS decrypt, any other S3 object, log contents, sibling Lambda code and DynamoDB data. PR runs are also gated by a credential-free `tf-supply-chain-guard` job |
| `aws-resume-ci/aws-resume-infra-apply` | `repo:aumair658@58346411/projects@1337327941:environment:aws-resume-prod-infra` (environment with required reviewer, as all three are) | Create/update/delete on the stack's resources: by name where the ARN has one (incl. WAF web ACL, CloudFront Function, Function URL), by `Project=aws-resume` tag for CloudFront distributions/ACM. IAM writes only on `role/aws-resume-app/*` with the boundary attached. Explicit denies on `/aws-resume-ci/*`, the OIDC provider, managed-policy writes, boundary removal, users/keys, `sts:AssumeRole`, budgets/CloudTrail tampering, `pricingplanmanager:*`, Function URLs with auth type `NONE`, `lambda:AddPermission` to any principal but `cloudfront.amazonaws.com`, `DeleteFunctionConcurrency`, `EnableReplication*` (Lambda@Edge), untagged `CreateDistribution*`/`CreateWebACL`, state-bucket config and `aws-resume-bootstrap-*` (ADR-0009, SEC-012). A CI policy check keeps reserved concurrency at 2. State read/write (main key only; no access to the `edge-plan` key) |
| `aws-resume-ci/aws-resume-backend-deploy` | `repo:aumair658@58346411/projects@1337327941:environment:aws-resume-prod-backend` | `lambda:UpdateFunctionCode`, `PublishVersion`, `UpdateAlias`, `GetFunction*` on **the visitor-counter function ARN only**. No Function URL, permission or concurrency actions |
| `aws-resume-ci/aws-resume-frontend-deploy` | `repo:aumair658@58346411/projects@1337327941:environment:aws-resume-prod-frontend` | `s3:ListBucket` on the site bucket. `s3:PutObject`/`DeleteObject` on `site-bucket/*`. `cloudfront:CreateInvalidation` on **one distribution ARN** |
| `aws-resume-app/aws-resume-visitor-counter-exec` (runtime, not CI) | `lambda.amazonaws.com` | `dynamodb:UpdateItem`/`GetItem` on one table. Logs on one log group. Boundary-capped. The only runtime role (no brake role) |

Lesson from sibling projects: `tf_pr_reviewer/bootstrap/main.tf` trusts
`repo:<repo>:*`. That lets **any** workflow, on **any** branch or PR in the
monorepo, assume a role that can apply infrastructure. aws_resume should not
copy that. See ADR-0006.

### 4.3 Data classification

| Data | Classification | Where | Notes |
|---|---|---|---|
| Resume content (HTML, PDF) | **Public** | S3 site bucket, Git | Intentionally public. Take care not to commit a home address or phone number you don't want indexed |
| Visitor count | **Public** | DynamoDB | A single integer. No PII |
| Request logs (Lambda, CloudFront standard logs if the Free plan allows them) | **Internal** | CloudWatch Logs, 14-day retention | Can contain source IPs (personal data in some jurisdictions). Short retention, not exported |
| Terraform state | **Confidential** | S3 state bucket | Contains resource ARNs and config, no secrets by design. Versioned, encrypted, TLS-only, no public access |
| CI role ARNs | **Internal (non-secret)** | GitHub Actions *variables* | A role ARN on its own grants nothing. Matches the sibling-project convention |

### 4.4 Secrets inventory

The design deliberately has **no application secrets**:

- No AWS access keys (OIDC).
- No API keys. The counter API is public by design (through CloudFront). The
  `x-amz-content-sha256` header the browser sends is a hash of an empty
  body, not a secret.
- No database passwords. DynamoDB uses IAM.
- `GITHUB_TOKEN` is managed by GitHub, scoped per workflow, and expires with the job.

If a secret is ever added (for example a third-party analytics key), it goes in **SSM Parameter Store SecureString**
(free standard tier). Following the `tf_pr_bot` pattern, Terraform creates a
placeholder and the real value is set out-of-band, so it never lands in
state. gitleaks runs on every PR as the safety net.

### 4.5 Encryption

- In transit: HTTPS everywhere (viewer → CloudFront, CloudFront → S3 and
  Function URL origins, both SigV4-signed by OAC). The state bucket policy denies
  `aws:SecureTransport = false`.
- At rest: SSE-S3 on both buckets and the AWS-owned key on DynamoDB. A
  **customer-managed KMS key is deliberately not used**: it costs $1/month
  per key while idle and adds no real protection for public data. tfsec and
  checkov will flag this (for example "no CMK"). Record those as documented
  suppressions with a reason, not silent ignores.

---

## 5. Operability

- **Logging:** Lambda logs go to CloudWatch with 14-day retention, JSON
  format with system log level WARN (drops the per-invocation START/END/REPORT
  lines, so a flood can't run up log ingestion; verify in Phase 3).
  CloudFront standard logging (v2) to a private, encrypted
  `aws-resume-cf-logs-<account-id>` S3 bucket with a **30-day lifecycle
  expiry** stays planned, **but the Free plan's feature table lists access
  logs only for Pro and above** (ADR-0010). Owner decision 2026-12-01: try
  it in Phase 4; if the Free plan blocks it, leave it off and track an
  alternative as tech debt. The logs contain viewer IPs (personal data), so retention
  stays short and they are never exported. WAF logging stays off (billed
  separately); use the console's sampled requests.
- **Alarms** (CloudWatch, 10 free per month), all to the `aws-resume-alerts`
  SNS topic (email): Lambda `Errors > 0` (5 min), Lambda `Throttles > 0`
  (also the abuse signal for `/api/*`, since concurrency is 2), DynamoDB
  `ThrottledRequests > 0`, CloudFront `5xxErrorRate > 5%`, CloudFront
  `Requests` > 15,000 per 5 min (static flood notice). Plus the
  bootstrap-owned billing alarm (`EstimatedCharges` > $10) on its own topic.
  6 alarms in total. CloudFront metrics live in us-east-1, which is another
  reason to stay in that region. Not alarms, but also alerting: the
  bootstrap EventBridge edge-guard rule (→ `aws-resume-bootstrap-security-alerts`,
  ADR-0009 §3a) and a weekly scheduled GitHub Actions check that the
  distribution is still on the `FREE` plan (ADR-0010 §2). **No automatic brake** (ADR-0010, proposed).
  The break-glass runbook (`docs/runbooks/abuse.md`) sets the counter's
  reserved concurrency to 0; a `workflow_dispatch` infra apply restores it.
- **Reserved concurrency** (ADR-0010): visitor counter 2. Caps the Lambda
  abuse bill and isolates it from sibling Lambdas in the shared account's
  pool.
- **Budget:** $5/month with email alerts at 50%, 80% and 100% actual, plus
  100% forecasted. It is created in bootstrap so it exists before any spend.
  It's an alert, not a brake: data refreshes only a few times a day.
- **Teardown/rebuild:** everything except bootstrap resources and the domain
  registration can be destroyed and recreated by `terraform destroy/apply`.
  The site bucket uses `force_destroy = false`. A destroy needs a deliberate
  bucket empty first, which is documented. The CloudFront Free-plan
  subscription lives in its own admin-run root `infra/edge-plan/` (ADR-0010
  §2). **Build order:** bootstrap → main (first apply, `edge_plan_active =
  false`, no alias records) → `edge-plan` → main (`edge_plan_active = true`,
  aliases). **Teardown order:** main PR (`edge_plan_active = false`, remove
  `prevent_destroy` from the distribution and web ACL) → `edge-plan` destroy
  (Free cancels immediately, so continue in the same sitting) → empty the
  bucket and destroy main → bootstrap last, if ever.

---

## 6. Region

**us-east-1** _(assumption)_. Reasons: the ACM certificate for CloudFront
must be in us-east-1 anyway, CloudFront metrics and alarms live there, the
sibling projects already use it (`AWS_REGION: us-east-1` in
`.github/workflows/tf_pr_reviewer-terraform.yml`), and a single region keeps
the Terraform free of provider aliases. Latency to the API is a non-issue for
a counter.

---

## 7. Cost estimate

Prices were checked on 2026-10-23 against the AWS pricing pages (see the
ADRs for sources). The traffic assumption is about 5,000 page views per
month, which is generous for a personal resume.

| Item | Unit price | Expected usage | Est. monthly |
|---|---|---|---|
| Route 53 hosted zone | $0.50/zone/month on pay-as-you-go; **covered by the CloudFront Free plan when attached to it** (≤ 50 records) | 1 zone | **$0.00** if attached, else $0.50 |
| Route 53 queries | $0.40/M standard. Alias → CloudFront is free (incl. the `*.<domain>` wildcard) | almost all alias | ~$0.00 |
| Domain registration (.com) | ~$15/year _(varies by TLD, check at purchase)_ | 1 | **~$1.25** (bills while idle) |
| ACM public cert | free | 1 | $0.00 |
| CloudFront | **Flat-rate Free plan**: $0, 1M requests + 100 GB/month allowance, **no overage charges** (sustained excess may degrade delivery) | <1 GB, <50k req | $0.00 |
| AWS WAF web ACL (2 rate rules) + CloudFront Functions | Bundled in the Free plan (5 WAF rules max) | 1 ACL, 2 functions | $0.00 |
| CloudFront invalidations | First 1,000 paths/month free | a handful of changed paths per deploy | $0.00 |
| EventBridge edge-guard rule | AWS service events on the default bus are not charged _(not re-verified in this pass; check when implementing)_ | a few matches/month | ~$0.00 |
| S3 (site + state) | ~$0.023/GB-month + requests; the Free plan adds 5 GB of S3 Standard credits | <50 MB | ~$0.00 |
| Lambda Function URL | No charge beyond Lambda | ~5k | $0.00 |
| Lambda | Always-free: 1M requests + 400k GB-s/month | ~5k invocations | $0.00 |
| DynamoDB | Always-free: 25 GB + 25 RCU/25 WCU provisioned | 1 RCU / 1 WCU, KB of data | $0.00 |
| DynamoDB PITR | ~$0.20/GB-month | KB | ~$0.00 |
| CloudWatch Logs / alarms | 5 GB logs free, 10 alarms free | <100 MB, 6 alarms (incl. the bootstrap billing alarm) | $0.00 |
| CloudFront standard logs (S3) | S3 storage for the logs, 30-day expiry (if the Free plan allows them, ADR-0010) | <100 MB | ~$0.00 |
| SNS email | 1,000 email notifications free | a handful | $0.00 |
| AWS Budgets | budgets without actions are free | 1 | $0.00 |
| **Total** | | | **~$1.25/month** with a custom domain (registration only), **~$0.00/month** without |

**Items that bill while idle:** the domain registration, and the Route 53
hosted zone ($0.50) only if it isn't attached to the Free plan. Nothing else
does. **Watch-out:** the WAF web ACL is free only while the distribution is
on the plan; if the plan is ever cancelled without removing the ACL, it bills
≥ $5/month on pay-as-you-go. Optional add-ons that would add idle cost: a
customer-managed KMS key ($1/month per key), Route 53 DNSSEC (needs a KMS
key, so $1/month), a paid flat-rate tier.

**Abuse cost (corrected, ADR-0010, proposed):** the earlier "$26/month"
figure assumed the attacker sends only 10 rps, and is withdrawn. The design
now **caps the bill by construction and degrades instead**:

- **CloudFront:** the flat-rate Free plan has no overage charges, whatever
  the traffic. Sustained use far above 1M requests / 100 GB a month may slow
  delivery. WAF-blocked requests don't count.
- **Direct calls to the Function URL:** 403 before invocation, so no Lambda
  charge (very likely; AWS doesn't say so explicitly, so a Phase 3 test
  checks that the `Invocations` metric stays 0 after a direct flood).
- **`/api/*` through CloudFront:** Lambda is capped at 2 concurrent, and
  Lambda limits a function to 10× its concurrency in requests per second,
  so at most **≈ 20 invocations/s**; the rest get 429 without invoking. That
  is **≈ $0.35–0.45/day, ≈ $11–14/month theoretical maximum** if saturated
  24/7 (corrected 2026-12-01 from $55–110, SEC-019a). The `Throttles` alarm
  emails within minutes and the runbook sets concurrency to 0 ($0).
  DynamoDB stays capped by 1 WCU.
- **Random paths and hosts:** a viewer-request CloudFront Function with an
  exact path allow-list (and a `Host` check) returns a 404 at the edge for
  anything that isn't on the site, so cache-busting floods never reach S3
  ($0, ADR-0010 §5).
- **DNS:** a wildcard alias `*.<domain>` → CloudFront makes random-subdomain
  A/AAAA queries free alias answers (ADR-0010 §2a, SEC-017). Other query
  types on random names still bill past the plan's 1M/month DNS allowance;
  that narrow residual is left to the billing alarm. So the "no uncapped
  per-request bill" claim holds for the **HTTP path**, not for every DNS
  query type.
- **A compromised apply run** could try to reopen a bill (public invoke
  permission, raised concurrency, Lambda@Edge, an off-plan distribution).
  ADR-0009's SEC-012 denies, CI check and edge-guard alert cover these.
- The ≤ 300 KB PDF and the `Cache-Control` rules stay, now to protect the
  plan's allowance and the site's speed rather than the bill. Assets use
  fixed names with short browser `max-age` and an invalidation of the
  changed paths on each deploy (no fingerprinting, ADR-0010 §2).

---

## 8. Proposed repository layout

Following the monorepo conventions from `tf_pr_reviewer` (workflows at the
repo root, namespaced as `<project>-<purpose>.yml`, with path filters):

```
aws_resume/
  PLAN.md
  docs/architecture/          # this doc + adr/
  infra/
    bootstrap/                # run by hand, state in its own bucket (state bucket, OIDC roles, boundary, budget, alerts)
    edge-plan/                # admin-run: CloudFront Free-plan subscription only (state key aws_resume/edge-plan/terraform.tfstate)
    *.tf                      # main stack (remote state), modules/ as needed
  backend/                    # Lambda source + tests
  frontend/                   # static site source
.github/workflows/
  aws_resume-infra.yml
  aws_resume-backend.yml
  aws_resume-frontend.yml
```

`PLAN.md` calls the workflows `infra.yml`, `backend.yml` and `frontend.yml`.
This design proposes the `aws_resume-` prefix to match the existing
`tf_pr_reviewer-terraform.yml` convention and avoid clashes in the shared
`.github/workflows/` directory.

---

## 9. ADR index

| ADR | Title | Status |
|---|---|---|
| [0001](adr/0001-static-site-hosting.md) | Static site hosting: private S3 + CloudFront with OAC | Accepted |
| [0002](adr/0002-infrastructure-as-code-tool.md) | IaC tool: Terraform | Accepted |
| [0003](adr/0003-backend-runtime.md) | Backend runtime: API Gateway HTTP API + Lambda (Python) | Accepted, amended by 0009; API Gateway replaced by a Function URL, and the only route is `POST /api/visits`, per 0010 (proposed) |
| [0004](adr/0004-data-store.md) | Data store: DynamoDB, provisioned minimal capacity | Accepted |
| [0005](adr/0005-domain-and-dns.md) | Domain and DNS: Route 53 + ACM, custom domain | Accepted, amended by 0010 (proposed): wildcard alias + cert name |
| [0006](adr/0006-ci-authentication.md) | CI authentication: GitHub OIDC, environment-pinned roles per pipeline | Accepted, amended by 0008, 0009 |
| [0007](adr/0007-terraform-remote-state.md) | Terraform remote state: dedicated S3 bucket with native locking | Accepted, amended by 0008, 0010 |
| [0008](adr/0008-plan-role-read-policy-and-pr-plan-hardening.md) | Plan role: custom read policy and PR plan hardening (SEC-002) | Proposed |
| [0009](adr/0009-iam-namespacing-boundary-and-escalation-guards.md) | IAM namespacing, permissions boundary and escalation guards (SEC-003) | Proposed |
| [0010](adr/0010-function-url-and-flat-rate-edge.md) | Abuse cost ceiling: Function URL behind CloudFront OAC, reserved concurrency, CloudFront flat-rate Free plan (SEC-004 option (a), SEC-010) | Proposed (rewritten 2026-11-30; file name kept from the earlier brake draft) |

Amendments by 0008–0010 take effect when the owner accepts them. Until then,
the original text of 0001, 0003, 0005, 0006 and 0007 stays binding. 0008–0010
were amended on 2026-12-01 with the owner's decisions on the
[ADR-0008–0010 security review](../security/adr-0008-0010-review-2026-12-01.md)
(SEC-012 to SEC-019) and remain Proposed.

---

## Owner decisions (answered 2026-10-28)

The answers below are already reflected in this overview and the ADRs.

| # | Question | Decision |
|---|---|---|
| 1 | Custom domain? | **Yes.** The owner will buy one in Route 53 (ADR-0005). The domain name is still to be chosen. The code keeps the domain optional until then |
| 2 | Region | **`us-east-1`** |
| 3 | Backend scope | **Visitor counter only** for v1. No PII-handling features |
| 4 | Frontend | **Plain HTML/CSS plus vanilla JS**, with a clean, polished design. No framework or build step beyond minification |
| 5 | AWS account | **Same account** as the sibling projects. Group resources with the `aws-resume-` name prefix and the `Project = aws-resume` tag (ADR-0002) |
| 6 | Free-tier type | **Legacy account**, created well before 15 July 2025. The 12-month free tier has ended. Always-free tiers (Lambda, DynamoDB, CloudFront, CloudWatch) still apply. API Gateway bills at $1/M requests from the first request (cents at this scale; API Gateway is dropped by ADR-0010, proposed) |
| 7 | Lambda language | **Python** |
| 8 | CloudFront logs | **On.** Standard logs go to a private S3 bucket with 30-day expiry (§5). They help debugging and security forensics and satisfy the scanner check. Short retention because they contain viewer IPs. **Revised 2026-12-01:** the Free plan may not allow them (ADR-0010). Try in Phase 4; if blocked, leave off and track an alternative as tech debt |
| 9 | CloudFront flat-rate plan | ~~Stay on pay-as-you-go~~ (2026-10-28). **Revised 2026-11-30: move to the flat-rate Free plan** (no overage charges, bundled WAF and hosted zone), as part of SEC-004 option (a) (ADR-0010, proposed) |
| 10 | Approval gates | **Required reviewer on all three** environments: `aws-resume-prod-{infra,backend,frontend}`. The repo is public, so environment protection rules are free |

### Still open

- **Domain name:** the code keeps the domain optional until it's bought.
- **CloudFront standard logs on the Free plan (ADR-0010):** decided
  2026-12-01: try enabling them in Phase 4. If the Free plan doesn't allow
  them, leave them off (no paid tier) and track "another way to keep
  CloudFront logs" as a tech-debt item in PLAN.md.
- **Free-plan eligibility:** AWS says accounts "using AWS Free Tier" aren't
  eligible. The account is legacy and past its 12-month tier, so it should
  qualify; confirm in the console before Phase 4.
