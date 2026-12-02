# 0009. IAM namespacing, permissions boundary and escalation guards
Status: Proposed
Date: 2026-11-30 (amended 2026-12-01 for the
[ADR-0008–0010 security review](../../security/adr-0008-0010-review-2026-12-01.md):
SEC-012 cost-escalation guards, SEC-014 test design)

Amends: ADR-0006 ("Privilege-escalation guard for the apply role"),
ADR-0002 (isolation "from the IAM name-prefix scoping"), ADR-0003 (the Lambda
execution role's name/path).
Addresses: security review finding SEC-003.

## Context

ADR-0006 lets the infra apply role create IAM roles named `aws-resume-*` only
with the `aws-resume-boundary` permissions boundary attached. The
[design security review](../../security/design-review-2026-10-28.md) (SEC-003)
found four gaps:

1. **The name prefix covers the things it must protect.** The four CI roles
   and the boundary are also named `aws-resume-*`.
2. **`iam:PermissionsBoundary` isn't evaluated on every IAM write.** It is
   not checked on `UpdateAssumeRolePolicy`, `CreatePolicyVersion`,
   `SetDefaultPolicyVersion`, `TagRole` or `UpdateRole`. So the apply role
   could rewrite the boundary's content (`CreatePolicyVersion` with
   `"Action":"*"`), or make itself trusted by an attacker's account.
3. **The boundary's content was never specified.** A boundary that allows
   `iam:*` or `sts:AssumeRole` contains nothing.
4. **CloudFront, ACM and API Gateway use ID-based ARNs**, so name scoping
   leaves them open across the whole account. (ADR-0010, proposed, removes
   API Gateway from the stack; CloudFront and ACM remain.)

The same "prefix covers the guardrails" problem also applies to
bootstrap-owned non-IAM resources. The state bucket is
`aws-resume-tfstate-<acct>`, which matches an `aws-resume-*` S3 grant.

**Owner decision (2026-11-30): accept all recommendations** (Option B below).

**Amendment (owner decision 2026-12-01, SEC-012).** The follow-up review
found that, with no IAM escalation at all, the apply role could still undo
ADR-0010's cost ceiling: grant `lambda:AddPermission` to `*` on the
`AWS_IAM` Function URL (any AWS account can then sign calls directly),
raise or delete reserved concurrency, attach a Lambda@Edge function (billed
pay-as-you-go even on the Free plan, and not capped by reserved
concurrency), or create a second distribution or web ACL outside the plan.
§3, §4 and §6 now cover these. For new distributions and web ACLs the owner
chose **tag-on-create plus an alert**, not a blanket deny, so a rebuild
needs no policy toggle.

## Options considered

### A. Keep name-prefix scoping (`aws-resume-*`) + boundary condition (ADR-0006 as written)
- **Pros:** Already designed. One naming rule.
- **Cons:** Doesn't work, for the four reasons above. Rejected.
- **Rough cost:** $0.

### B. IAM paths as namespaces + explicit denies + an allow-list boundary + tag conditions + simulator tests
- **Pros:** Guardrails (CI roles, boundary) live in a path the apply role
  can't write to. Explicit denies close the actions the boundary condition
  doesn't cover. Tag conditions cover ID-ARN services. Automated tests prove
  the denials, and keep proving them as the policies change. Every piece is
  standard AWS practice and easy to explain in an interview.
- **Cons:** More policy text. IAM paths have a few gotchas (below). Tag
  conditions can't cover every resource type (CloudFront OAC). Tests need
  AWS credentials in CI.
- **Rough cost:** $0.

### C. Take IAM writes away from CI entirely; create app roles in bootstrap
- **Pros:** No `iam:Create*/Put*/Pass*` in CI at all, so most escalation
  paths simply don't exist.
- **Cons:** Every app-role change (for example a new Lambda function)
  becomes a manual, local admin run. That conflicts with "all
  changes reach AWS through CI", and it moves risk to the owner's laptop.
  Roles end up far from the resources they serve.
- **Rough cost:** $0.

### D. A separate AWS account for aws_resume (AWS Organizations)
- **Pros:** The strongest isolation from sibling projects. Account-wide
  wildcards stop mattering.
- **Cons:** The owner already chose a shared account (owner decision 5).
  Adds Organizations, SSO and cross-account bootstrap. Doesn't fix
  escalation *within* aws_resume by itself.
- **Rough cost:** $0, but a lot of extra complexity.

## Decision

**Option B.** It has six parts.

### 1. Namespaces (IAM paths)

| Namespace | Contains | Created by |
|---|---|---|
| `/aws-resume-ci/` | `aws-resume-infra-plan`, `aws-resume-infra-apply`, `aws-resume-backend-deploy`, `aws-resume-frontend-deploy` roles, and the `aws-resume-boundary` managed policy | Bootstrap (manual, admin) |
| `/aws-resume-app/` | Runtime roles: `aws-resume-visitor-counter-exec` (the only one today) | Main stack (infra apply role) |

ARNs then look like `arn:aws:iam::<acct>:role/aws-resume-ci/aws-resume-infra-apply`
and `arn:aws:iam::<acct>:policy/aws-resume-ci/aws-resume-boundary`. IAM
paths have three gotchas worth knowing:

- Role **names** are unique account-wide regardless of path. A path is a
  namespace for ARN matching, not a separate folder of names.
- `aws:PrincipalArn` in resource policies includes the path. The STS
  assumed-role ARN does not
  (`arn:aws:sts::<acct>:assumed-role/aws-resume-infra-apply/<session>`).
- The GitHub repo variables holding role ARNs must include the path.

Bootstrap-owned **non-IAM** resources keep their names (ADR-0007's state
bucket). They're protected by name in the explicit denies below. Any new
bootstrap-owned resource (for example SEC-007's CloudTrail bucket and
EventBridge rules) either avoids the `aws-resume-` prefix or uses
`aws-resume-bootstrap-*`, which the apply role is denied.

### 2. Apply role: what it may do in IAM (allow)

| Allow | Resource | Condition |
|---|---|---|
| `iam:CreateRole`, `iam:PutRolePolicy`, `iam:DeleteRolePolicy`, `iam:PutRolePermissionsBoundary` | `role/aws-resume-app/*` | `iam:PermissionsBoundary` = boundary ARN |
| `iam:UpdateAssumeRolePolicy`, `iam:UpdateRole`, `iam:UpdateRoleDescription`, `iam:TagRole`, `iam:UntagRole`, `iam:DeleteRole`, `iam:Get*`/`iam:List*` on roles | `role/aws-resume-app/*` | — |
| `iam:PassRole` | `role/aws-resume-app/*` | `iam:PassedToService` = `lambda.amazonaws.com` |

App roles use **inline policies only**. The apply role has no
`AttachRolePolicy`, no `CreatePolicy`, and no policy-version actions. So no
managed policy (AWS-managed or customer-managed) is ever attached by CI, and
there's no policy content to rewrite. App roles must never use
`aws:PrincipalTag` conditions, because the apply role can `TagRole`.

### 3. Apply role: explicit denies

An explicit Deny wins over any Allow, including allows added by mistake later.

| Deny | Resource / condition | Closes |
|---|---|---|
| `iam:*` | `role/aws-resume-ci/*`, `policy/aws-resume-ci/*`, `oidc-provider/token.actions.githubusercontent.com` | Editing itself, the other CI roles, the boundary or the shared OIDC provider |
| `iam:CreatePolicy`, `iam:CreatePolicyVersion`, `iam:SetDefaultPolicyVersion`, `iam:DeletePolicyVersion`, `iam:AttachRolePolicy`, `iam:AttachUserPolicy`, `iam:AttachGroupPolicy` | `*` | Rewriting any managed policy; attaching admin policies |
| `iam:DeleteRolePermissionsBoundary` | `*` | Removing a boundary |
| `iam:CreateRole`, `iam:PutRolePolicy`, `iam:PutRolePermissionsBoundary` | `*` when `iam:PermissionsBoundary` ≠ boundary ARN | Creating or editing a role without the boundary |
| `iam:UpdateAssumeRolePolicy` | `NotResource`: `role/aws-resume-app/*` | Trusting an attacker's account on any other role |
| `iam:PassRole` | `NotResource`: `role/aws-resume-app/*`; or when `iam:PassedToService` ≠ `lambda.amazonaws.com` | Passing a CI or sibling role, or passing to EC2 or another service |
| `iam:*User*`, `iam:*Group*`, `iam:*AccessKey*`, `iam:*LoginProfile*`, `iam:*ServiceSpecificCredential*`, `iam:*SAMLProvider*`, `iam:*OpenIDConnectProvider*` | `*` | Creating humans, keys or federation |
| `sts:AssumeRole` | `*` | Role chaining (Terraform here never needs it) |
| `budgets:*`, `cloudtrail:StopLogging`, `cloudtrail:DeleteTrail`, `cloudtrail:UpdateTrail`, `cloudtrail:PutEventSelectors`, `organizations:*`, `account:*` | `*` | Disabling the guardrails that detect misuse |
| `pricingplanmanager:*` | `*` | Moving CloudFront to a paid flat-rate tier or cancelling the Free plan (the subscription is bootstrap-owned, ADR-0010) |
| `lambda:CreateFunctionUrlConfig`, `lambda:UpdateFunctionUrlConfig` | `*` when `lambda:FunctionUrlAuthType` ≠ `AWS_IAM` | Making the counter's Function URL public (`NONE`), which would reopen the direct path (ADR-0010) |
| `lambda:AddPermission` | `*` when `lambda:Principal` ≠ `cloudfront.amazonaws.com` (`StringNotEquals`; a missing key also denies) | **SEC-012.** Granting `*`, another account or another service principal invoke rights on the `AWS_IAM` URL. That would let any AWS account sign requests and call the URL directly, bypassing CloudFront, WAF and the plan, without ever touching the `NONE` deny |
| `lambda:DeleteFunctionConcurrency` | `function:aws-resume-*` | **SEC-012.** Removing the counter's reserved concurrency, which moves it to the shared pool (1,000 concurrency, 10,000 RPS) and removes the Lambda cost cap. Raising the value via `PutFunctionConcurrency` has no condition key, so it's caught by the CI policy check below instead |
| `lambda:EnableReplication*` | `*` | **SEC-012.** Lambda@Edge. Its invocations bill pay-as-you-go on every plan tier and ignore reserved concurrency |
| `s3:*` except `GetObject`/`PutObject` on the state key, `Get/Put/DeleteObject` on `.tflock` and `ListBucket` (written as `NotAction`) | state bucket and its objects (this also covers the `edge-plan` state key from ADR-0010 §2, which the apply role can't read or write) | Changing the state bucket's policy, versioning or lifecycle, or deleting old versions |
| `*` | `*aws-resume-bootstrap-*` resources | Future bootstrap-owned resources |
| `cloudfront:CreateDistribution`, `cloudfront:CreateDistributionWithTags`, `wafv2:CreateWebACL` | `*` when `aws:RequestTag/Project` ≠ `aws-resume` (`StringNotEquals`; a missing tag also denies) | **SEC-012.** Untagged edge resources outside the tag scope. Written as an explicit deny (not just a conditional allow) so the simulator can assert `explicitDeny`. Whether `wafv2:CreateWebACL` supports `aws:RequestTag` is to be confirmed in the service authorization reference when writing the policy; if not, fall back to name scoping (`aws-resume-*`) plus the alert below |

#### 3a. Guards that IAM can't express (SEC-012)

- **Reserved concurrency stays at 2: CI policy check.** IAM has no
  condition key for the concurrency *value*, so a plan diff of
  `reserved_concurrent_executions = 2 → 500` would pass IAM. The infra
  pipeline runs a conftest (or checkov custom) rule on `terraform show -json
  tfplan` that fails unless the counter's planned
  `reserved_concurrent_executions == 2`. It runs in a job **without AWS
  credentials** that consumes the plan JSON as an artifact, on PRs and on
  the main-branch plan before the apply approval. The break-glass runbook's
  `0` is applied by hand outside Terraform, so the check doesn't fight it.
- **Alerts on edge creation and Lambda permission changes.** A bootstrap-owned
  EventBridge rule `aws-resume-bootstrap-edge-guard` (us-east-1, where
  CloudFront and CLOUDFRONT-scope WAF management events land) matches
  CloudTrail management events:
  - CloudFront `CreateDistribution*` (prefix match covers `CreateDistribution`
    and `CreateDistributionWithTags`)
  - WAF `CreateWebACL`
  - Lambda `AddPermission*`, `PutFunctionConcurrency*`,
    `DeleteFunctionConcurrency*` (prefix match, because CloudTrail records
    versioned names such as `AddPermission20150331v2`)

  Target: the bootstrap-owned SNS topic **`aws-resume-bootstrap-security-alerts`**
  (email to the owner), the same topic SEC-007's IAM/OIDC/root/trail rules
  use. It is **not** the main stack's `aws-resume-alerts`, because the apply
  role can delete that one. The `aws-resume-bootstrap-*` deny above stops the
  apply role from deleting or editing the topic, its policy, the rule or its
  target. The billing alarm keeps its own `aws-resume-bootstrap-billing-alerts`
  topic (ADR-0010). Expected noise: one email per normal concurrency change or
  rebuild, which is rare and is itself a useful audit trail. Depends on the
  SEC-007 CloudTrail trail being in place.

### 4. Tag conditions for ID-ARN services

The tag `Project = aws-resume` (already applied by `default_tags`, ADR-0002)
acts as the ownership marker:

| Service | Create | Update / delete / read |
|---|---|---|
| CloudFront distributions | `cloudfront:CreateDistribution` and `CreateDistributionWithTags` only with `aws:RequestTag/Project = aws-resume` (the provider sends tags at create time) | `aws:ResourceTag/Project = aws-resume` |
| ACM certificates | `acm:RequestCertificate` with `aws:RequestTag/Project = aws-resume` | `aws:ResourceTag/Project = aws-resume` |
| WAF web ACLs (SEC-012) | `wafv2:CreateWebACL` only with `aws:RequestTag/Project = aws-resume`, in addition to the name scope below | name scope |

Name-based ARNs, so scoped by name instead of tags (ADR-0010): WAF web ACLs
(`wafv2:*` on `global/webacl/aws-resume-*/*`; `wafv2:AssociateWebACL` is not
used, CloudFront attaches the ACL through the distribution's `web_acl_id`),
CloudFront Functions (`cloudfront:*Function*` on `function/aws-resume-*`) and
the Function URL (`lambda:*FunctionUrlConfig` on `function:aws-resume-*`).

**Tag integrity.** Tag-based access is only as strong as the control over
tags. Otherwise the apply role could tag a sibling's distribution
`Project=aws-resume` and then edit it. So:

- `TagResource` (and the ACM equivalent) is allowed only where
  `aws:ResourceTag/Project` is already `aws-resume`.
- Removing or changing the `Project` key is denied (`aws:TagKeys` contains
  `Project` on untag requests).

**Known gaps (accepted, documented):**

- **CloudFront OAC** has no tag condition keys. Create/update/delete on OACs
  is allowed on `*`. Impact: a compromised apply run could edit a sibling's
  OAC. No sibling uses CloudFront today. The Free plan (ADR-0010) allows only
  managed cache, origin-request and response-headers policies, so the only
  custom ID-ARN objects are two OACs (S3 and Lambda). The apply role needs no
  `cloudfront:*ResponseHeadersPolicy*`, `*CachePolicy*` or
  `*OriginRequestPolicy*` write actions.

### 5. The boundary: an exact allow-list

`aws-resume-boundary` is the **ceiling** for every app role. Each role's
inline policy is the **exact grant**, pinned to specific ARNs. The boundary
allows only:

| Allow | Resource | Needed by |
|---|---|---|
| `dynamodb:GetItem`, `dynamodb:UpdateItem` | `table/aws-resume-*` | visitor counter |
| `logs:CreateLogStream`, `logs:PutLogEvents` | `log-group:/aws/lambda/aws-resume-*:*` | visitor counter |

(The brake-role entries from the option (b) draft of ADR-0010 are removed;
there is no brake Lambda.)

and explicitly denies:

| Deny | Condition | Why |
|---|---|---|
| `iam:*`, `sts:*`, `organizations:*`, `account:*` | — | No identity or account control from an app role, ever |
| Everything except `logs:CreateLogStream`/`PutLogEvents` (`NotAction`) | `ArnNotLike` `lambda:SourceFunctionArn` = `arn:aws:lambda:us-east-1:<acct>:function:aws-resume-*`. **Never** `…IfExists`: a missing key must still mean deny (SEC-014; AWS says to use ARN operators for this key) | App-role credentials only work from **inside** an aws-resume Lambda. A role whose trust policy was altered to admit an outside account (the residual `UpdateAssumeRolePolicy` risk) gets nothing useful. **Logs exception, corrected rationale (SEC-014):** AWS documents that Lambda *does* add the source function ARN to the `CreateLogStream`/`PutLogEvents` calls it makes for the function, so the exception isn't strictly needed. It's kept as belt and braces so a key-propagation surprise can never silently break logging; the cost is that a misused role could write junk into `aws-resume` log groups, which is harmless. Verify with a real invocation in Phase 3 before relying on it. |

### 6. Escalation tests as a CI check

A test table in `aws_resume/infra/bootstrap/tests/` lists
`(principal, action, resource, context keys, expected result)`. A script
evaluates each row and fails on any mismatch.

**Test the policy under review, not the deployed one (SEC-014).** The
bootstrap policies (apply role, plan role, boundary) are kept as JSON
templates in the repo and rendered by bootstrap (`templatefile`). On a PR,
the script renders the PR's templates and calls
**`aws iam simulate-custom-policy`** with `--policy-input-list` (the
role's identity policy) and `--permissions-boundary-policy-input-list`
(the boundary, for app-role rows). This needs no access to the live roles,
so a PR that deletes a deny fails *on the PR*. `simulate-principal-policy`
stays for the post-apply local run and the weekly drift run, where
"what's deployed" is exactly the question.

**Assert the exact decision.** Every guard row (each §3 deny, each boundary
deny) must return `EvalDecision == explicitDeny`, not just "denied". An
`implicitDeny` on a guard row is a failure: it means the deny statement is
broken and only the allow-list happens to be missing the action, which a
later widened allow would silently undo.

Expected **denials** (all `explicitDeny`) include at least:

- Apply role:
  - `iam:CreatePolicyVersion` and `SetDefaultPolicyVersion` on the boundary
  - `iam:UpdateAssumeRolePolicy` and `PutRolePolicy` on each CI role,
    including itself
  - `iam:CreateRole` on `role/aws-resume-app/x` with no boundary or a
    different one, and on `role/aws-resume-x` (wrong path)
  - `iam:AttachRolePolicy` (`AdministratorAccess`) on an app role
  - `iam:DeleteRolePermissionsBoundary`
  - `iam:PassRole` of a CI role, and of an app role to `ec2.amazonaws.com`
  - `iam:DeleteOpenIDConnectProvider`
  - `iam:CreateUser`/`CreateAccessKey`
  - `budgets:DeleteBudget`, `cloudtrail:StopLogging`
  - `s3:PutBucketPolicy` on the state bucket
  - `cloudfront:UpdateDistribution` and `TagResource` on a distribution with
    `Project = other`
  - an untagged `cloudfront:CreateDistribution` and
    `CreateDistributionWithTags` (`aws:RequestTag/Project` absent, and
    `= other`)
  - an untagged `wafv2:CreateWebACL` (SEC-012)
  - `pricingplanmanager:UpdateSubscription`/`CancelSubscription`
    (action names to confirm against the service authorization reference)
  - `lambda:UpdateFunctionUrlConfig` on the counter with
    `lambda:FunctionUrlAuthType = NONE`
  - `lambda:AddPermission` on the counter with `lambda:Principal = *`, with
    an outside account ID, and with `apigateway.amazonaws.com` (SEC-012)
  - `lambda:DeleteFunctionConcurrency` on the counter (SEC-012)
  - `lambda:EnableReplication` and `lambda:EnableReplication*` on the
    counter (SEC-012, Lambda@Edge)
  - `sns:DeleteTopic`/`SetTopicAttributes` on
    `aws-resume-bootstrap-security-alerts`, `events:DeleteRule`/`RemoveTargets`
    on `aws-resume-bootstrap-edge-guard` (§3a)
- Plan role (ADR-0008):
  - `ssm:GetParameter`, `secretsmanager:GetSecretValue`, `kms:Decrypt`
  - `s3:GetObject` on another bucket's object and on the CF log bucket
  - `logs:GetLogEvents`
  - `lambda:GetFunction` on a sibling function
  - `s3:PutObject` on the state key
  - `s3:PutObject` and `s3:DeleteObject` on the `.tflock` key (SEC-015)
- App roles (once they exist): `iam:CreateRole`, `sts:AssumeRole`, and any
  action with `lambda:SourceFunctionArn` absent

It also includes a few expected **allows** (create an app role *with* the
boundary, pass an app role to Lambda, update a tagged distribution,
`lambda:AddPermission` with `lambda:Principal = cloudfront.amazonaws.com`,
`lambda:PutFunctionConcurrency` on the counter, a tagged
`CreateDistributionWithTags` and a tagged `wafv2:CreateWebACL` named
`aws-resume-edge`). Without them, a policy that denies everything would pass
the test suite.

The simulator evaluates identity policies and the permissions boundary.
Condition keys must be supplied as context entries. It doesn't replace a
real test, so run each new deny once for real in Phase 2.

**Where it runs:**

1. Locally, after every bootstrap run (`simulate-principal-policy` against
   the deployed roles).
2. In the infra pipeline on PRs touching `aws_resume/infra/bootstrap/**`,
   using the plan role and **`simulate-custom-policy` on the PR's rendered
   policy JSON** (the plan role gets `iam:SimulateCustomPolicy` on `*`,
   ADR-0008).
3. Weekly on a schedule, to catch console drift. A scheduled run has a
   `ref:refs/heads/main` subject, not `pull_request`. It needs the main-only
   plan identity proposed under SEC-006, and stays manual until that exists.

## Consequences

- **Security:** Each SEC-003 escalation path now hits an explicit deny,
  shown by a test. The apply role is still powerful within the stack. It can
  delete the site, the table or the Function URL (the distribution and web
  ACL carry `prevent_destroy`, ADR-0010), which the deletion protection and
  approval gate address separately. Cost escalation through the new
  surfaces (SEC-012) hits an explicit deny (`AddPermission` to anyone but
  CloudFront, `DeleteFunctionConcurrency`, Lambda@Edge, untagged edge
  creates), the concurrency CI check or the edge-guard alert. Residual risks:
  1. It can make an *app* role trust an outside account. That role is
     capped by the boundary and made near-useless outside Lambda by the
     `lambda:SourceFunctionArn` deny. SEC-007's Access Analyzer and
     `UpdateAssumeRolePolicy` alert detect it.
  2. CloudFront OACs are account-wide.
  3. It can still create a *tagged* second distribution or web ACL (no
     blanket deny, by owner choice) and grant it invoke rights
     (`lambda:Principal` = CloudFront; IAM can't pin the source ARN on
     `AddPermission`). Either lands on pay-as-you-go, outside the Free plan.
     Detected, not prevented: the edge-guard rule emails on every
     `CreateDistribution*`, `CreateWebACL` and `AddPermission`, and the
     approval gate shows the plan diff first.
  4. It can raise reserved concurrency through a PR that also edits the CI
     check. That needs the reviewer to miss two changes; the
     `PutFunctionConcurrency` alert is the backstop.
- **Bootstrap:** creates the CI roles and the boundary under
  `/aws-resume-ci/`, carries the full apply-role deny list and the boundary
  allow-list as JSON templates (tested with `simulate-custom-policy`), and
  the `aws-resume-bootstrap-security-alerts` topic plus the
  `aws-resume-bootstrap-edge-guard` EventBridge rule (§3a). The CloudFront
  Free-plan subscription is **not** in bootstrap any more; it has its own
  `infra/edge-plan/` root (ADR-0010 §2). Role ARN repo variables change to
  include the path.
- **Infra pipeline:** app roles in the main stack set
  `path = "/aws-resume-app/"`,
  `permissions_boundary = <boundary ARN>` and inline policies only. A new
  escalation-test job (`simulate-custom-policy`) runs on bootstrap PRs, and a
  credential-free conftest job checks reserved concurrency = 2 on every plan.
  Terraform `default_tags` must always include `Project` (they already do),
  or creates of CloudFront and ACM resources fail.
- **Backend pipeline:** its role (`/aws-resume-ci/aws-resume-backend-deploy`)
  is unchanged apart from the path. It has no Function URL, permission or
  concurrency actions.
- **Frontend pipeline:** role path only.
- **Cost:** $0.

Sources: [Permissions boundaries](https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_boundaries.html);
[IAM actions and condition keys](https://docs.aws.amazon.com/service-authorization/latest/reference/list_awsidentityandaccessmanagementiam.html);
[CloudFront actions and condition keys](https://docs.aws.amazon.com/service-authorization/latest/reference/list_amazoncloudfront.html) (`CreateDistribution(WithTags)` supports `aws:RequestTag`; `distribution` supports `aws:ResourceTag`; OAC and response-headers policies have no condition keys);
[ACM condition keys](https://docs.aws.amazon.com/service-authorization/latest/reference/list_awscertificatemanager.html);
[Lambda function URL condition keys (`lambda:FunctionUrlAuthType`)](https://docs.aws.amazon.com/lambda/latest/dg/urls-auth.html);
[`lambda:SourceFunctionArn`](https://docs.aws.amazon.com/lambda/latest/dg/permissions-source-function-arn.html);
[IAM policy simulator](https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_testing-policies.html).
