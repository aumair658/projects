# aws_resume — Plan & Task Tracker

An AWS-hosted resume site, built with AI assistance but gated by a secure
CI/CD pipeline. This file is the single source of truth for what's done,
what's in progress, and what's next.

**Status legend:** `[x]` done · `[~]` in progress · `[ ]` not started

---

## How the AI tooling is split

Different mechanisms for different jobs — not everything should be an agent.

| Mechanism | What it is | Used for |
|---|---|---|
| **Subagents** (`.claude/agents/`) | Separate context + restricted tools; doesn't share the author's reasoning | Roles needing independent judgment: architect, security, reviewer |
| **Skills** (`.claude/skills/`) | Reusable playbooks loaded into the current session | Repeatable procedures, e.g. "add a Lambda endpoint", "add a TF module" |
| **Hooks** (`settings.json`) | Deterministic scripts run by the harness | Always-on rules: `terraform fmt`/`tfsec` after edits, block `.env` writes |
| **CI pipelines** | The real gate | Nothing reaches AWS without passing CI. Agents advise; CI enforces. |

### Roles

| Role | Implementation | Notes |
|---|---|---|
| Architect | Subagent `aws-resume-architect` (read + write docs only) | Produces design docs & ADRs in `docs/architecture/`, which I approve |
| Code generation | Main session + skills | Not a separate agent. I write a good share myself; Claude pairs |
| Security | Subagent (read-only) + `/security-review` + CI scanners | Independent of the code author's context |
| Code review | `/code-review` locally + PR review step in CI | Fits the open-PR-and-stop workflow |

### CI/CD pipelines (GitHub Actions, monorepo path filters)

| Pipeline | Trigger paths | Stages |
|---|---|---|
| `infra.yml` | `aws_resume/infra/**` | fmt → validate → tfsec/checkov → `plan` as PR comment → `apply` on merge (approval required) |
| `backend.yml` | `aws_resume/backend/**` | lint → unit tests → Semgrep → package → deploy Lambda code (approval required) |
| `frontend.yml` | `aws_resume/frontend/**` | build → test → S3 sync → CloudFront invalidation (approval required) |

Cross-cutting: GitHub **OIDC → IAM role** (no long-lived AWS keys), one
least-privilege role per pipeline, gitleaks secret scanning, branch
protection + required checks on `main`.

---

## Tasks

### Phase 0 — Setup
- [x] Decide AI tooling approach (agents vs skills vs hooks vs CI)
- [x] Create this plan/tracker
- [x] Create architect subagent (`.claude/agents/aws-resume-architect.md`)

### Phase 1 — Architecture
- [x] Run architect agent → draft architecture overview (`docs/architecture/overview.md`)
- [x] Architect drafts ADRs (hosting, IaC tool, backend runtime, data store, domain/DNS, CI auth, remote state) — ADR 0001–0007
- [x] Answer the open questions in `docs/architecture/overview.md` (see "Owner decisions" section)
- [ ] Choose and buy the domain name in Route 53
- [x] Review & approve architecture + ADRs (accepted 2026-10-28)
- [x] Create security subagent (`.claude/agents/aws-resume-security.md`); have it critique the approved design → `docs/security/design-review-2026-10-28.md`
- [x] Owner decides on security findings SEC-001–SEC-011, then fold the fixes into ADRs/tasks (2026-11-30: SEC-002 → ADR-0008, SEC-003 → ADR-0009, SEC-004 + SEC-010 → ADR-0010. SEC-001 fixed in `tf_pr_reviewer` (PR #23). SEC-005–009 and SEC-011 are implementation requirements, tracked as tasks below)
- [x] Security review of ADRs 0008–0010 → `docs/security/adr-0008-0010-review-2026-12-01.md` (SEC-012–SEC-019)
- [x] Owner decides on SEC-012–019 and the fixes are folded into ADRs 0008–0010, overview and tasks (2026-12-01: SEC-012 → ADR-0009; SEC-013, SEC-017, no fingerprinting → ADR-0010; SEC-014 → ADR-0009 §6; SEC-015 → ADR-0008; SEC-016/018/019 → ADR-0010 notes + tasks below)
- [ ] Review & accept ADRs 0008–0010 (proposed 2026-11-30; 0010 rewritten the same day for SEC-004 option (a); all three amended 2026-12-01 for the follow-up review)
- [x] (SEC-019d) Account Lambda concurrency quota checked: `ConcurrentExecutions` = 1,000 (≥ 102 needed for reserved concurrency 2)
- [x] ADR-0010 open questions: CloudFront logs → try in Phase 4, tech debt if blocked; random paths → edge 404 allow-list (owner, 2026-12-01)
- [ ] Confirm Free-plan eligibility in the console before Phase 4
- [ ] (SEC-011) Turn on GitHub secret scanning + push protection for the repo

### Phase 2 — Foundations & infra pipeline
- [ ] Repo layout: `infra/` (+ `infra/bootstrap/`), `backend/`, `frontend/`, `docs/`
- [x] Bootstrap (manual): budget alert ($5/mo) first — ADR-0007. Applied 2026-12-15; state migrated from local to `aws_resume/bootstrap/terraform.tfstate` in the state bucket 2026-12-16 (versioned, so no manual backups)
- [x] Bootstrap: activate `Project` as a cost allocation tag; create `aws-resume` Resource Group — ADR-0002
- [ ] Terraform remote state (dedicated S3 bucket, `use_lockfile` native locking, Terraform ≥ 1.10) — ADR-0007
- [ ] Per-pipeline IAM roles (infra-plan, infra-apply, backend-deploy, frontend-deploy) under IAM path `/aws-resume-ci/`, reusing the existing GitHub OIDC provider via data source — ADR-0006, ADR-0009
- [ ] Plan role: custom allow-list read policy (no `ReadOnlyAccess`) + explicit denies (SSM/Secrets Manager/KMS, other S3 objects, log contents, sibling Lambda code, DynamoDB data); **no S3 write/delete at all, incl. the `.tflock` key** (SEC-015); `iam:SimulateCustomPolicy` on `*` (SEC-014); iterate on AccessDenied — ADR-0008
- [ ] Apply role: IAM allow on `role/aws-resume-app/*` only (inline policies, boundary required) + full explicit-deny list (incl. `pricingplanmanager:*` and Function URL auth type `NONE`) + tag conditions/tag integrity for CloudFront/ACM; name scoping for WAF web ACL, CloudFront Functions, Function URL; no `apigateway:*` — ADR-0009, ADR-0010
  - [ ] (SEC-012) deny `lambda:AddPermission` unless `lambda:Principal` = `cloudfront.amazonaws.com`; deny `lambda:DeleteFunctionConcurrency` and `lambda:EnableReplication*`; explicit deny on `CreateDistribution*`/`wafv2:CreateWebACL` without `aws:RequestTag/Project = aws-resume` (confirm `CreateWebACL` supports the key); no access to the `edge-plan` state key — ADR-0009 §3/§4
  - [ ] (SEC-012) Bootstrap SNS topic `aws-resume-bootstrap-security-alerts` (email) + EventBridge rule `aws-resume-bootstrap-edge-guard` on CloudFront `CreateDistribution*`, WAF `CreateWebACL`, Lambda `AddPermission*`/`PutFunctionConcurrency*`/`DeleteFunctionConcurrency*` — ADR-0009 §3a (needs the SEC-007 trail)
- [ ] `aws-resume-boundary` (path `/aws-resume-ci/`) as an exact allow-list for app roles, incl. the `lambda:SourceFunctionArn` deny written with **`ArnNotLike`, never `…IfExists`** (SEC-014; verify with a real invocation in Phase 3) — ADR-0009
- [ ] Escalation tests: `infra/bootstrap/tests/` table (expected denies + allows, incl. the SEC-012 rows). Bootstrap policies kept as JSON templates; **PRs run `simulate-custom-policy` on the PR's rendered JSON** (+ `--permissions-boundary-policy-input-list`); post-apply local and weekly runs use `simulate-principal-policy`; **guard rows must return `explicitDeny`** (SEC-014) — ADR-0009 §6
- [ ] Bootstrap: turn on "Receive CloudWatch billing alerts"; create `aws-resume-bootstrap-billing` alarm (`EstimatedCharges` > $10) → its own `aws-resume-bootstrap-billing-alerts` SNS topic (email) — ADR-0010
- [ ] (SEC-013) `infra/edge-plan/` root module (admin-run, never CI; state key `aws_resume/edge-plan/terraform.tfstate` in the state bucket): `aws_pricingplanmanager_subscription` (`plan_family = "CloudFront"`, `plan_tier = "FREE"`, distribution ARN + web ACL ARN via data sources; pin a provider version that has the resource, else a documented console step); attach the hosted zone to the plan in the console; README with the build order (bootstrap → main with `edge_plan_active = false` → edge-plan → main with `edge_plan_active = true`) and teardown order (aliases off + remove `prevent_destroy` → edge-plan destroy → main → bootstrap) — ADR-0010 §2
- [x] (SEC-007) CloudTrail multi-region trail (log file validation, deny-delete bucket policy), EventBridge → `aws-resume-bootstrap-security-alerts` SNS alerts for IAM/OIDC/budget/root-login/trail/edge events, IAM Access Analyzer, no root keys (PR #30, applied and end-to-end alert tested 2026-12-16)
- [ ] (SEC-007) Incident runbook
- [ ] Alert on changes to the trail bucket's policy/lifecycle (`PutBucketPolicy`, `DeleteBucketPolicy`, `PutBucketLifecycle` on `aws-resume-bootstrap-trail-*`): step one of deleting the logs isn't alerted today
- [ ] Access Analyzer: decide on legacy `github-actions-role` (`react-aws-cicd`, `repo:...:*` trust, `AmazonS3FullAccess` incl. this project's buckets) — delete or scope down
- [ ] (SEC-008) State bucket policy: deny object access to all but infra plan/apply roles + break-glass admin. CI roles get `aws_resume/prod/terraform.tfstate` (+ its `.tflock`) only — never `aws_resume/bootstrap/*` or `aws_resume/edge-plan/*` (tampered bootstrap state would turn the next admin apply into the attacker's tool)
- [ ] (SEC-010) "Account-shared resources" note naming the owner of the OIDC provider, CloudTrail, budget and billing alarm
- [ ] GitHub Environments `aws-resume-prod-{infra,backend,frontend}` (main-only; required reviewer on all three) + role ARN repo variables (ARNs include the IAM path)
- [ ] `aws_resume-infra.yml` pipeline (fmt, validate, tfsec/checkov, plan comment, gated apply) — named to match `tf_pr_reviewer-terraform.yml` convention
  - [ ] ADR-0008: credential-free `tf-supply-chain-guard` job gating the plan job (lock file, `external`/`http`, module sources, downloaded-module scan, `tf-deps-reviewed` label override); `terraform init -lockfile=readonly`; **`terraform plan -lock=false` on PR plans** (SEC-015); `labeled`/`unlabeled` triggers
  - [ ] ADR-0010: `workflow_dispatch` trigger (reconcile after a break-glass action); Semgrep + `test-function` unit tests on both CloudFront Functions' JS in a credential-free job
  - [ ] (SEC-012) credential-free conftest/checkov rule on `terraform show -json` (plan artifact): counter `reserved_concurrent_executions == 2`, on PR and main plans — ADR-0009 §3a
  - [ ] (SEC-005) pin every `uses:` to a commit SHA + Dependabot; `permissions: {}` top-level, per-job `id-token`/`pull-requests`; lock file with linux_amd64 hashes; exact `terraform_version`; scanners in jobs without AWS credentials; `${{ }}` only via `env:`; never `pull_request_target`/`workflow_run`
  - [ ] (SEC-006) main flow split into `plan` job (tfplan artifact + `terraform show` in summary) and gated `apply tfplan` job; main-only plan identity; `cancel-in-progress: false` on apply
- [ ] (SEC-006) Branch protection on `main`: required PRs + checks, no bypass, no force push; CODEOWNERS for `/.github/workflows/`; check that only `aws_resume-*.yml` references `aws-resume-prod-*`/role ARN vars; outside-collaborator workflow approval on, Actions-approving-PRs off; test environment/branch rules; document self-approval as a solo limitation
- [ ] gitleaks on every PR, on push to `main`, and once over full history (SEC-011)
- [ ] Hooks: auto `terraform fmt` / `tfsec` on edit
- [x] (Cross-project follow-up) tighten `tf_pr_reviewer` role trust from `repo:...:*` to environment/event-pinned `sub` (SEC-001 fixed in PR #23 and verified live; ticked 2026-12-01)
- [ ] (Cross-project, SEC-010) reserved concurrency for `tf_pr_bot`'s Function URL Lambda

### Phase 3 — Backend
- [ ] Backend infra via Terraform: Lambda (placeholder zip, `ignore_changes` on code, `live` alias, **reserved concurrency 2**, JSON logging with system log level WARN, exec role under `/aws-resume-app/` with boundary) + **Function URL** (`AuthType = AWS_IAM`, `qualifier = "live"`, no CORS) + DynamoDB (1 RCU/1 WCU, PITR, deletion protection) — ADR-0003/0004/0009/0010
  - [ ] (SEC-009, ADR-0010) Lambda resource policy on `live`: `lambda:InvokeFunctionUrl` **and** `lambda:InvokeFunction` for `cloudfront.amazonaws.com` with `AWS:SourceArn` = the distribution, nothing else; **`lambda:InvokedViaFunctionUrl = true` on the `InvokeFunction` statement** (SEC-019c); never log the event; CI roles never get invoke on the counter
  - [ ] Handler: only `POST /api/visits` with an empty body (404/405 otherwise); catch DynamoDB throttling → 503 without logging; **every** response, errors included, sets `Content-Type: application/json`, `X-Content-Type-Options: nosniff`, `Cache-Control: no-store` (SEC-016)
- [ ] Phase 3 tests (ADR-0010): (1) ~1,000 unsigned requests to the Function URL directly → expect 403, and **the function's `Invocations` metric stays 0 with no new log streams** (SEC-019b; replaces the next-day billing check, which can't detect it); (2) POST via CloudFront with a non-empty body and the empty-body hash → expect rejection; (3) confirm START/END/REPORT lines are suppressed at system log level WARN; (4) saturate concurrency 2 → expect 429 and the `Throttles` alarm (expect ≈ 20 RPS max, SEC-019a); (5) `curl -I` a 404, a 405 and a 429 → security headers present (SEC-016)
- [ ] Runbook `docs/runbooks/abuse.md` (set reserved concurrency to 0 for an `/api/*` flood, watch S3 request cost and disable the distribution if needed, support case, reconcile via `workflow_dispatch`) — ADR-0010
- [ ] Backend code + unit tests (pytest + moto)
- [ ] `aws_resume-backend.yml` pipeline (lint, test, Semgrep, package, update-function-code → publish-version → update-alias)

### Phase 4 — Frontend
- [ ] (Manual) Buy domain in Route 53, enable auto-renew + transfer lock — ADR-0005 (skip if no custom domain)
- [ ] Frontend infra via Terraform: private S3 + CloudFront (S3 OAC + **Lambda OAC** for the Function URL origin) + `/api/*` behaviour; WAF web ACL `aws-resume-edge` (CLOUDFRONT scope, 2 per-IP rate rules, no rule groups, no WAF logging; per-IP rules aren't relied on against IPv6 attackers, SEC-019e); import hosted zone; ACM (us-east-1) for `<domain>` + `*.<domain>`; CAA records; distribution alternate names `<domain>`, `www.<domain>`, `*.<domain>`; `prevent_destroy` on the distribution and web ACL (SEC-013) — ADR-0001/0005/0010
  - [ ] (SEC-013/SEC-017) `edge_plan_active` variable (default `false`) gating the alias A/AAAA records for apex, `www` and wildcard `*.<domain>`; flip to `true` by PR only after `infra/edge-plan/` has subscribed — ADR-0010 §2, §2a
  - [ ] Phase 4 one-off checks (SEC-013, SEC-019e): (a) what happens when an unsupported feature is enabled on a subscribed distribution; (b) whether any `cloudfront:` action can change the plan tier (if yes, add it to the apply-role denies); (c) the `/api/*` URI scope-down on the WAF rate rule is allowed on Free (else keep only the global rule)
- [ ] CloudFront standard logging (v2) → `aws-resume-cf-logs-<account-id>` bucket (private, encrypted, 30-day expiry). **Try it on the Free plan; if blocked, leave it off and open the tech-debt item in Phase 5** (ADR-0010)
- [ ] Viewer-request **CloudFront Function** `aws-resume-path-allowlist` on the default behaviour: exact path allow-list + `Host` check (apex and `www` only), edge 404 for anything else, `/` → `/index.html`; frontend build fails (credential-free job) if it would upload a file not on the list. Test: known path 200, unknown path and random subdomain edge 404 with no S3 request — ADR-0010 §5
  - [ ] (SEC-018) compare the raw `event.request.uri` exactly (no decode/lowercase/normalise); rewrite only exactly `/`; object lookup `ALLOWED[uri] === true`; generated 404 carries the full header set and an inline body (SEC-016); `test-function` unit tests for `/index%2Ehtml`, `/Index.html`, `/index.html/`, `//index.html`, `/a/../index.html`
  - [ ] (SEC-004/SEC-009) default behaviour managed `CachingOptimized` + `GET`/`HEAD` only; `/api/*` managed `CachingDisabled` + managed `AllViewerExceptHostHeader` (only behaviour allowing POST); managed policies only (Free plan); bucket policy grants CloudFront `s3:GetObject` only
  - [ ] (SEC-009, ADR-0010) viewer-response **CloudFront Function** `aws-resume-security-headers` on both behaviours (no custom response-headers policy on the Free plan): CSP `default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'` + `Permissions-Policy` + HSTS ≥ 1 year `includeSubDomains` (no preload yet) + `X-Content-Type-Options`, `X-Frame-Options`, `Referrer-Policy`. Header set defined once as a constant shared with the allow-list function (SEC-016: viewer-response doesn't run on origin status ≥ 400)
  - [ ] Alarm CloudFront `Requests` > 15,000/5 min → alerts topic — ADR-0010
  - [ ] (SEC-008) CF log bucket policy: deny object access except the infra roles, break-glass admin and `delivery.logs.amazonaws.com` (with `aws:SourceAccount`/`aws:SourceArn`)
- [ ] Resume site + calls to backend API (`POST /api/visits`, same-origin, empty body, header `x-amz-content-sha256: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`); render the count with `textContent`/`Number()`, never `innerHTML`; page works when the API returns 429/403/5xx
- [ ] `aws_resume-frontend.yml` pipeline (build, test, S3 sync with Cache-Control, invalidation)
  - [ ] ADR-0010 §2 (owner decision 2026-12-01, no fingerprinting): fixed names (`index.html`, `app.js`, `styles.css`, `resume.pdf`, …); `Cache-Control` `public, max-age=300, s-maxage=86400` for HTML/CSS/JS and `public, max-age=86400` for the PDF, images and favicon (no `immutable`); `cloudfront create-invalidation` for exactly the paths the sync changed (first 1,000 paths/month free); CI check that the PDF is ≤ 300 KB

### Phase 5 — Hardening & polish
- [ ] Create code-review subagent / CI PR review step
- [ ] Skills for repeated patterns (add as they emerge, not before)
- [ ] Monitoring & alarms (CloudWatch → `aws-resume-alerts` SNS email: Lambda errors/throttles, DynamoDB throttles, CloudFront 5xx rate, CloudFront requests; 14-day log retention). Total incl. bootstrap billing alarm: 6 (free tier is 10)
- [ ] Abuse game day: run the `abuse.md` runbook end to end (concurrency → 0, confirm the page still renders, reconcile via `workflow_dispatch`) — ADR-0010
- [ ] Scheduled weekly escalation-test run (needs the SEC-006 main-only plan identity) — ADR-0009
- [ ] (SEC-013) Same weekly scheduled job: "still on FREE" check via the PricingPlanManager read API (read-only grant on the main-only plan identity, not the PR plan role); fails if no active `FREE` subscription or ARNs don't match. Run the script by hand weekly until the identity exists — ADR-0010 §2
- [ ] **Tech debt (only if the Free plan blocked standard logs):** find another way to keep CloudFront logs (e.g. CloudFront metrics + WAF sampled requests are not enough for forensics; evaluate alternatives vs a paid tier)
- [ ] Document tfsec/checkov suppressions with cost rationale (no WAF logging, no CMK, no CloudFront logs if the Free plan rules them out)
- [ ] README with architecture diagram + Testing section

---

## Decisions log

| Date | Decision |
|---|---|
| 2026-10-23 | Use subagents for architect/security/review, main session + skills for codegen, CI as the enforcement gate |
| 2026-10-23 | ADR-0001 (proposed): static hosting on private S3 + CloudFront with OAC; WAF deferred |
| 2026-10-23 | ADR-0002 (proposed): Terraform (≥ 1.10) as the IaC tool; bootstrap + main root configs |
| 2026-10-23 | ADR-0003 (proposed): API Gateway HTTP API + Lambda (Python, arm64), routed via CloudFront `/api/*` |
| 2026-10-23 | ADR-0004 (proposed): DynamoDB with provisioned 1 RCU/1 WCU as a cost ceiling |
| 2026-10-23 | ADR-0005 (proposed): custom domain via Route 53 + ACM (us-east-1); domain optional in code |
| 2026-10-23 | ADR-0006 (proposed): OIDC roles pinned to GitHub Environments; separate read-only plan role; permissions boundary |
| 2026-10-23 | ADR-0007 (proposed): dedicated S3 state bucket with native S3 locking (no DynamoDB lock table) |
| 2026-10-28 | Owner answers: custom domain (buy in Route 53), us-east-1, visitor counter only, plain HTML/CSS/JS frontend, same AWS account |
| 2026-10-28 | Naming `aws-resume-*`; tags `Project=aws-resume`, `Environment=prod`, `ManagedBy=terraform`, `Repo`; `Project` activated as a cost allocation tag |
| 2026-10-28 | CloudFront standard logs on → private S3 log bucket, 30-day expiry |
| 2026-10-28 | Required-reviewer approval on all three pipelines; Python for Lambda; CloudFront stays on pay-as-you-go |
| 2026-10-28 | ADRs 0001–0007 accepted. Design security review: proceed with fixes (1 Critical, 3 High, 3 Medium, 3 Low, 1 Info) |
| 2026-11-30 | Owner decisions on the security review: SEC-002 Option A, SEC-003 accept all, SEC-004 Option (a) close the direct path and cap the edge (changed the same day from Option (b) brake), SEC-010 reserved concurrency. SEC-005–009 and SEC-011 become implementation tasks. Owner decision 9 revised: CloudFront moves from pay-as-you-go to the flat-rate Free plan |
| 2026-11-30 | ADR-0008 (proposed): plan role gets a custom allow-list read policy + explicit denies (no `ReadOnlyAccess`); credential-free supply-chain guard before PR plans; PR plans keep credentials. Amends 0006, 0007 |
| 2026-11-30 | ADR-0009 (proposed): IAM paths `/aws-resume-ci/` vs `/aws-resume-app/`, apply-role explicit denies, allow-list boundary, tag conditions for ID-ARN services, simulator escalation tests. Amends 0002, 0003, 0006. Updated for the 0010 rewrite (no API Gateway or brake role; denies on `pricingplanmanager:*` and `NONE` Function URLs) |
| 2026-11-30 | ADR-0010 (proposed, rewritten for SEC-004 option (a)): API Gateway replaced by a Lambda Function URL (`AWS_IAM`) behind CloudFront Lambda OAC; counter is `POST` with an empty body + fixed `x-amz-content-sha256`; reserved concurrency 2; CloudFront on the flat-rate Free plan (bootstrap-owned subscription, mandatory WAF web ACL with per-IP rate rules, security headers via CloudFront Function); caching/PDF-size rules kept; billing alarm as backstop, no brake. Worst case: CloudFront $0 (degrades instead), Lambda ≤ ~$2–4/day. Amends 0001, 0003, 0007 |
| 2026-12-01 | CloudFront logs: try on the Free plan in Phase 4; if blocked, leave off and track an alternative as tech debt. ADR-0010 §5: edge 404 for unknown paths via a CloudFront Function exact allow-list (random-path S3 cost → $0) |
| 2026-12-01 | Security review of ADRs 0008–0010 (0 Critical, 0 High, 1 Medium, 5 Low, 2 Info). Owner accepts all recommendations; ADRs 0008–0010 amended and stay Proposed. SEC-001 confirmed fixed and verified live (PR #23) |
| 2026-12-01 | ADR-0008 amended (proposed): PR plans run `-lock=false`; plan role loses every S3 write/delete incl. `.tflock` (SEC-015); gains `iam:SimulateCustomPolicy` (SEC-014) |
| 2026-12-01 | ADR-0009 amended (proposed): deny `AddPermission` unless principal is CloudFront, deny `DeleteFunctionConcurrency` and `EnableReplication*`, CI check that reserved concurrency = 2; new distributions/web ACLs need the `Project` request tag (no blanket deny) + EventBridge edge-guard alert to the bootstrap-owned `aws-resume-bootstrap-security-alerts` topic (SEC-012). Tests use `simulate-custom-policy` on the PR's JSON and assert `explicitDeny`; boundary uses `ArnNotLike`; logs rationale corrected (SEC-014) |
| 2026-12-01 | ADR-0010 amended (proposed): Free-plan subscription in its own admin-run `infra/edge-plan/` root (state key `aws_resume/edge-plan/terraform.tfstate`), `prevent_destroy` on distribution + web ACL, alias records gated by `edge_plan_active`, weekly "still on FREE" check from the main-only plan identity, build/teardown order (SEC-013); wildcard `*.<domain>` alias + wildcard cert + alternate name + Host check in the allow-list, "no uncapped bill" narrowed to the HTTP path (SEC-017); fixed asset names + per-deploy invalidation instead of fingerprinting, KeyValueStore marked Pro-only; worst case corrected to ≈ $11–14/month (20 RPS = 10× concurrency); SEC-016/018/019 implementation notes |
| 2026-12-01 | ADR-0005 status: amended by 0010 (proposed) for the wildcard alias and cert. ADR-0003 status: only route is `POST /api/visits` (0010) |
| 2026-12-16 | Bootstrap state moved from local (gitignored, hand-backed-up) to the state bucket, key `aws_resume/bootstrap/terraform.tfstate`, with `use_lockfile`. Versioning replaces manual backups. First apply on a fresh account still uses local state, then `init -migrate-state` |
| 2026-12-16 | 2b split: 2b-i = boundary + plan/apply roles (IAM allows, §3 guards, state access); 2b-ii = escalation tests. Backend/frontend deploy roles move to Phase 3/4 with the resources they're pinned to; apply-role service allows are added as resources are written. Correction to ADR-0009 §3/§6: `cloudfront:CreateDistributionWithTags` is an API, not an IAM action (it's authorized as `cloudfront:CreateDistribution` + `TagResource`), so the deny and test rows use `CreateDistribution` only |
