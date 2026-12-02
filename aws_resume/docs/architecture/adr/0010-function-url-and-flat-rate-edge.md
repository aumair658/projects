# 0010. Abuse cost ceiling: Function URL behind CloudFront OAC, reserved concurrency, CloudFront flat-rate Free plan
Status: approved
Date: 2026-11-30 (rewritten 2026-11-30 for SEC-004 option (a); the earlier
option (b) "automatic brake" draft was never accepted and is replaced;
amended 2026-12-01 for the
[ADR-0008–0010 security review](../../security/adr-0008-0010-review-2026-12-01.md):
SEC-013 subscription lifecycle, SEC-017 wildcard DNS alias, fixed asset
names + invalidation instead of fingerprinting, SEC-016/018/019
implementation notes and corrected worst case)

Amends: ADR-0003 (replaces API Gateway HTTP API with a Lambda Function URL;
its Option B becomes the decision, and its "Accepted gap" is closed),
ADR-0001 (revisits Option D: CloudFront moves to the flat-rate **Free** plan,
which requires an associated AWS WAF web ACL), ADR-0007 (the budget is an
alert, not a brake; bootstrap gains a billing alarm; the plan
subscription gets its own `infra/edge-plan/` root and state key), ADR-0005 (wildcard `*.<domain>` alias and certificate name,
§2a), and the overview's "Abuse cost" paragraph (§7) and owner decision 9.
Related: ADR-0009 (paths, boundary, tag conditions; the brake role it
mentioned no longer exists).
Addresses: security review findings SEC-004 and SEC-010.

## Context

The overview claimed an attacker could cost "about $26/month". The
[design security review](../../security/design-review-2026-10-28.md) (SEC-004)
showed that isn't a bound:

1. **API Gateway bills per request received.** Stage throttling protects
   Lambda and DynamoDB, not the API Gateway bill, and the `execute-api` URL is
   reachable directly. At 1,000 rps that's about $2,600/month.
2. **CloudFront pay-as-you-go has no cap.** After the always-free 1 TB and
   10M requests it bills per GB and per request. Caching protects the origin,
   not the bill: a cache hit still bills data transfer out.
3. **AWS Budgets is not a brake.** Data refreshes up to three times a day and
   nothing acts on the alert.

SEC-010 adds that every Lambda in the shared account draws from one regional
concurrency pool (limit 1,000), so a flood on `tf_pr_bot`'s public Function
URL can starve the counter, and vice versa.

**Owner decisions:** SEC-010, reserved concurrency for the counter
(2026-11-30). SEC-004 was first decided as option (b), an automatic brake,
and a draft of this ADR was written for it. On **2026-11-30 the owner changed
SEC-004 to option (a): close the direct path and cap the edge.** This
rewrite records that.

### What was verified (2026-11-30)

| # | Question | Finding | Status |
|---|---|---|---|
| 1a | Flat-rate **Free** plan allowance | 1M requests and 100 GB data transfer per month. "Usage allowances are not hard limits." | Confirmed (CloudFront dev guide) |
| 1b | What happens above the allowance | "You will not incur overage charges, regardless of how much you exceed your allowance." The first spike up to 3× in a month is accommodated. Sustained excess over 2–3 months "might" lead to delivery being adjusted (fewer or more distant edges, lower performance). Requests blocked by AWS WAF and DDoS mitigations don't count. So the outcome is **degraded, not billed** | Confirmed |
| 1c | What's bundled in Free | CloudFront, ACM cert, an AWS WAF web ACL (5 rules, incl. IP-based rate limiting, geo blocking; rule *groups* not allowed), CloudFront Functions, the Route 53 hosted zone fee and queries **if the zone is attached to the plan** (50 records max), 5 GB of S3 Standard storage credits. Lambda@Edge, WAF logs to S3, extra CloudWatch metrics and other logs are billed separately | Confirmed |
| 1d | **A WAF web ACL is mandatory** on a plan distribution and can't be removed without leaving the plan | "You must have an AWS WAF Web ACL associated with your distribution if you're using a pricing plan." | Confirmed |
| 1e | OAC (S3 and Lambda), custom-domain ACM cert, `/api/*` behaviour | OAC: Free = yes. ACM cert: yes (one apex domain per plan). Cache behaviours: up to 5 on Free (we need 2) | Confirmed (OAC for a *Lambda* origin on Free is not mentioned separately; OAC is listed without restriction) |
| 1f | Managed vs custom policies | Free includes **managed** cache, origin-request and response-headers policies only. **Custom** cache and origin-request policies are Business and above; **custom response-headers policies are Business and above.** Our managed `CachingOptimized`, `CachingDisabled` and `AllViewerExceptHostHeader` are fine. **The custom CSP headers policy from SEC-009 is not** (see Decision §4) | Confirmed in the feature table. Whether the console *blocks* subscription or just doesn't bundle the feature is **unconfirmed**; design assumes it blocks |
| 1g | Standard logging v2 to S3 | The feature table lists "Access Logs" for Pro and above, not Free. The "unsupported features" list names only *real-time* logs and suggests standard logs as the alternative. **Unconfirmed** whether a Free-plan distribution can keep standard logging; check at subscription time. **Owner decision 2026-12-01:** try it in Phase 4; if blocked, leave it off and track an alternative as tech debt |
| 1h | Account eligibility | Not eligible if "your account is using AWS Free Tier". The owner's account is a legacy account past its 12-month tier. **Unconfirmed** how this is evaluated for legacy accounts; the console will say |
| 1i | Lifecycle | A distribution on a plan can't be deleted until the plan is cancelled; Free plans cancel immediately. Disabling a distribution doesn't stop plan charges (irrelevant at $0) | Confirmed |
| 1j | Terraform support | AWS added a PricingPlanManager API, CLI and CloudFormation (`AWS::PricingPlanManager::Subscription`) in September 2026. The Terraform AWS provider has `aws_pricingplanmanager_subscription` (`plan_family`, `plan_tier = "FREE"`, `resource_arns` = exactly one distribution ARN and one WAF web ACL ARN; destroying a Free subscription cancels it immediately) | Confirmed via the Pulumi registry (bridged from the Terraform provider). **The provider version that added it is unconfirmed**; pin it when implementing |
| 2 | OAC + Function URL and POST | "If you use PUT or POST methods with your Lambda function URL, your users must compute the SHA256 of the body and include the payload hash value of the request body in the `x-amz-content-sha256` header … Lambda doesn't support unsigned payloads." CloudFront needs **both** `lambda:InvokeFunctionUrl` and `lambda:InvokeFunction` in the function's resource policy (required for new URLs since October 2025), with `AWS:SourceArn` = the distribution | Confirmed (CloudFront and Lambda dev guides) |
| 3 | Are failed `AWS_IAM` auth calls billed? | AWS docs say unsigned or unauthorised calls get **403 Forbidden**; they don't say anything about billing. Lambda bills per invocation, and a 403 at the URL auth layer never invokes the function. A third-party write-up states these requests aren't charged | **Not stated by AWS. Treated as "not billed as invocations" (very likely). Checked in Phase 3 by confirming the `Invocations` metric stays 0 after a direct unsigned flood (a next-day cost check can't detect it: 1,000 calls sit inside the free tier, SEC-019b)** |

## Options considered

### A. Close the direct path and cap the edge (review option a), **chosen by the owner**
Lambda Function URL (`AuthType = AWS_IAM`) as the CloudFront origin for
`/api/*`, signed by an OAC; small reserved concurrency; CloudFront on the
flat-rate Free plan (with its mandatory WAF web ACL).
- **Pros:** The only option that turns "unbounded" into "degraded" **by
  construction**, with no reaction time. Direct calls to the URL are rejected
  before invocation. CloudFront can't produce an overage bill. The Lambda bill
  is capped by concurrency (and Lambda's 10×-concurrency RPS limit). Removes API Gateway (one less service,
  one less ID-ARN service for ADR-0009). The bundled WAF and Route 53 zone fee
  are a bonus ($0.50/month saved).
- **Cons:** Reverses ADR-0003's choice (no stage throttling, a less common
  OAC-for-Lambda setup). POST needs the `x-amz-content-sha256` header. The
  Free plan forbids custom response-headers policies (the CSP moves to a
  CloudFront Function) and may not include standard access logs. A WAF web
  ACL becomes mandatory. The plan subscription is a new piece of lifecycle
  (cancel before destroy). Abuse leads to a degraded site rather than a bill,
  which is the intended trade-off.
- **Rough cost:** $0 for CloudFront, WAF and the hosted zone. Worst case is a
  bounded Lambda bill (below) plus a slower site.

### B. Keep the HTTP API and add an automatic brake (review option b), **dropped**
Alarms → SNS → a brake Lambda that throttles the stage, disables the
`execute-api` endpoint and disables the distribution.
- **Pros:** Keeps ADR-0003 as accepted. A good detect-and-respond pattern to
  talk about.
- **Cons (why it was dropped):** (1) AWS doesn't document whether throttled
  (429) or disabled-endpoint (403) requests are billed, so the direct path
  could keep costing about $86/day at 1,000 rps until a human deleted the
  API. (2) It's reactive: 5–15 minutes of alarm-to-brake lag at full price,
  and slow attacks under the thresholds were only caught hours later by the
  billing alarm. (3) Anyone could trigger it on purpose and take the site
  down (deliberate self-DoS), and it added a privileged runtime role
  (`UpdateDistribution` on a full config).
- **Rough cost:** $0 idle; tens to hundreds of dollars in a heavy attack.

### C. Accept the risk, document the worst case, add WAF on trigger (review option c)
- **Pros:** No new components.
- **Cons:** WAF on pay-as-you-go is ≥ $5/month once on and can't cover the
  direct `execute-api` path. Relies on a human reading a budget email hours
  late. The bill stays unbounded.
- **Rough cost:** $0 until triggered, then ≥ $5/month plus whatever accrued.

### Sub-decision: counter HTTP method under OAC
| Option | Pros | Cons |
|---|---|---|
| `GET /api/visits` increments | No payload hash needed | A GET with side effects: crawlers, link prefetchers and browser retries inflate the count; any third-party page can trigger it with an `<img>` tag |
| **`POST /api/visits` with an empty body** | Correct HTTP semantics. The SHA-256 of an empty body is a constant, so the browser just sends a fixed header. A cross-site HTML form can't add that header, and a cross-origin `fetch` with a custom header needs a CORS preflight we never answer, so other sites can't drive the counter from a visitor's browser | One non-obvious header to explain (a good interview point) |
| POST with a JSON body | Room for future fields | The browser must hash the body with `crypto.subtle` on every call; no need for a body today |

### Sub-decision for SEC-010: how much reserved concurrency
| Option | Pros | Cons |
|---|---|---|
| None | Nothing to configure | No isolation from sibling floods, and no cost cap on the Lambda |
| **2** | Real traffic (~5k/month, peaks ~1 rps, ~20–50 ms per call) never needs more. Halves the worst-case Lambda bill compared with 5. Leaves 998 unreserved (Lambda needs ≥ 100) | A genuine burst above 2 concurrent gets a 429 (the page still renders, just without a count) |
| 5 | More headroom | 2.5× the abuse ceiling for no real benefit |

Reserved concurrency itself is free.

## Decision

**Option A, with a `POST`-with-empty-body counter and reserved concurrency 2.**

### 1. Request path

```
browser ──HTTPS──► CloudFront (Free plan, WAF web ACL, two CloudFront Functions:
                   viewer-request path allow-list, viewer-response security headers)
   /*      ──OAC (SigV4, s3)────► private S3 bucket
   /api/*  ──OAC (SigV4, lambda)─► Lambda Function URL (AuthType AWS_IAM, qualifier "live")
                                      └─► Lambda aws-resume-visitor-counter (reserved concurrency 2)
                                             └─► DynamoDB (1 RCU / 1 WCU)
```

- **Function URL:** `aws_lambda_function_url` with `authorization_type =
  "AWS_IAM"` and `qualifier = "live"`. No CORS config (same origin). The event
  shape is payload format 2.0, the same one an HTTP API sends, so the handler
  barely changes.
- **Lambda resource policy (two statements, both on the `live` alias):**
  `lambda:InvokeFunctionUrl` and `lambda:InvokeFunction` for principal
  `cloudfront.amazonaws.com` with `AWS:SourceArn` =
  `arn:aws:cloudfront::<acct>:distribution/<dist-id>`. The
  `lambda:InvokeFunction` statement also carries the condition
  `lambda:InvokedViaFunctionUrl = true`, as AWS now recommends (SEC-019c),
  so it can't be used for a plain `Invoke` call. No other principal in the
  resource policy, and ADR-0009 now denies `lambda:AddPermission` for any
  principal but CloudFront (SEC-012). Precisely, "no other principal" means
  "no other principal *without account-level Lambda invoke rights*": for
  same-account principals, an identity policy alone is enough to call an
  `AWS_IAM` URL. Today that's only the owner's admin session. The CI roles
  have no invoke action on the counter, and must keep it that way.
  This replaces SEC-009's `execute-api` `source_arn` rule.
- **OAC:** a second `aws_cloudfront_origin_access_control` with
  `origin_access_control_origin_type = "lambda"`, `signing_behavior =
  "always"`, `signing_protocol = "sigv4"`.
- **`/api/*` behaviour:** managed `CachingDisabled` cache policy, managed
  `AllViewerExceptHostHeader` origin-request policy (the Function URL must see
  its own `Host`, and this policy forwards `x-amz-content-sha256`), allowed
  methods `GET, HEAD, OPTIONS, PUT, POST, PATCH, DELETE` (CloudFront offers
  only that set to enable POST; the handler returns 405 for anything but POST).
- **Route:** only `POST /api/visits`, empty body. The browser sends
  `x-amz-content-sha256: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`
  (SHA-256 of the empty string). Anything else returns 404/405 from the
  handler. Whether Lambda rejects a request whose body doesn't match the
  header is **unconfirmed**; the Phase 3 tests include sending a non-empty
  body with the empty-body hash.
- **What an attacker sees:** the Function URL host
  (`<id>.lambda-url.us-east-1.on.aws`) may leak, but any request not signed by
  this distribution's OAC gets **403 before the function runs**.
- **Response headers from the handler (SEC-016, implementation note).**
  CloudFront doesn't run viewer-response functions when the origin returns
  status ≥ 400, so the security-headers function (§4) never touches the
  handler's 404/405/429/503. The handler therefore sets `Content-Type:
  application/json`, `X-Content-Type-Options: nosniff` and `Cache-Control:
  no-store` on **every** response, errors included.

### 2. Edge: flat-rate Free plan + WAF

- **Subscription:** `aws_pricingplanmanager_subscription` with
  `plan_family = "CloudFront"`, `plan_tier = "FREE"`, `resource_arns` = the
  distribution ARN and the web ACL ARN. It is kept out of the main stack, so
  the CI apply role can never move the plan to a paid tier (Premium starts at
  $1,000/month) or cancel it. ADR-0009 adds `pricingplanmanager:*` to the apply
  role's explicit denies. If the AWS provider version in use lacks the
  resource, the fallback is a documented one-time console step ("Manage plan"
  on the distribution) in the `edge-plan` README.
- **Its own root module (SEC-013, owner decision 2026-12-01).** The
  subscription lives in **`aws_resume/infra/edge-plan/`**, a tiny root
  module that holds nothing else: not in `bootstrap/` (so teardown never
  needs `terraform destroy -target` next to the CI roles and state bucket)
  and not in the main stack. State: the existing state bucket, key
  **`aws_resume/edge-plan/terraform.tfstate`**, native S3 locking. It's run
  **by the owner locally** with an admin SSO session, never by CI; the plan
  role can't read the key and the apply role can't touch it (ADR-0008 §2,
  ADR-0009 §3). It reads the distribution and web ACL ARNs through `data`
  sources by name/tag rather than `terraform_remote_state`, so it needs no
  access to the main state.
- **Lifecycle guards (SEC-013).** In the main stack, the distribution and the
  web ACL carry `lifecycle { prevent_destroy = true }`, and their names (and
  any other ForceNew attribute) are treated as immutable. A change that
  would replace either one fails at plan time instead of half-way through
  an apply, and never leaves `edge-plan` pointing at a dead ARN. Replacing
  the subscription (for example a changed `resource_arns`) cancels the Free
  plan immediately, so `edge-plan` changes are rare and deliberate.
- **DNS waits for the plan (SEC-013).** The main stack has a variable
  `edge_plan_active` (default `false`). The Route 53 alias records (apex,
  `www` and the wildcard from §2a) are created only when it is `true`. ACM
  validation CNAMEs and CAA records don't depend on it. So the public domain
  never points at a pay-as-you-go distribution: until the subscription
  exists, the site is reachable only on its `*.cloudfront.net` name.
- **Build order:**
  1. `bootstrap/` (admin, local): budget, billing alarm, state bucket, CI
     roles, boundary, security-alerts topic and edge-guard rule.
  2. Main stack, first apply via CI with `edge_plan_active = false`:
     distribution and web ACL (briefly on pay-as-you-go, with no public DNS
     name pointing at them), cert, Lambda, table.
  3. `edge-plan/` (admin, local): subscribe both ARNs to Free; attach the
     hosted zone in the console. Confirm the plan shows `FREE`.
  4. Main stack via a normal PR: `edge_plan_active = true` creates the alias
     records.
- **Teardown order:**
  1. PR: `edge_plan_active = false` (removes the alias records first, so
     there is no dangling DNS) and remove `prevent_destroy` from the
     distribution and web ACL.
  2. `edge-plan/` (admin, local): `terraform destroy`. Free plans cancel
     immediately; from now the distribution and ACL are on pay-as-you-go, so
     do steps 2–3 in one sitting.
  3. Main stack: empty the site bucket, then `terraform destroy` (CI
     `workflow_dispatch` or admin).
  4. `bootstrap/` last, only if the whole project is being retired.
- **Weekly "still on FREE" check (SEC-013).** A **scheduled GitHub Actions
  job** (weekly, same workflow run as the ADR-0009 §6 drift tests) assumes
  the SEC-006 **main-only plan identity** and calls the PricingPlanManager
  read API (get/list subscriptions; exact action names to confirm against
  the service authorization reference, which lists no condition keys, so
  the grant is read-only on `*`). It fails, and GitHub emails the owner, if
  the distribution has no active subscription with `plan_tier = FREE` or the
  subscribed ARNs don't match the current distribution and web ACL. Why this
  and not the alternatives: it adds only a read permission, to an identity
  that can only run from `main`; the PR plan role doesn't get it, and no new
  runtime component (Lambda, role) is needed in AWS. EventBridge would only
  catch API-driven changes, not a silent fallback. Until the main-only
  identity exists, run the same script by hand each week.
- **Verify once in Phase 4 (SEC-013):** (a) what happens if an unsupported
  feature (for example real-time logs) is enabled on a subscribed
  distribution: rejected, or a silent move to pay-as-you-go; (b) whether any
  `cloudfront:` action can change the plan tier. If (b) is yes, add that
  action to the apply role's explicit denies (ADR-0009). Also note that
  heavy abuse may affect re-eligibility for Free on a rebuild ("historical
  CloudFront usage"), one more reason for `prevent_destroy`.
- **Hosted zone:** attach it to the plan in the console's **Manage plan**
  section (covers the $0.50/month fee; 50 records max, we need under 10).
  Whether `resource_arns` can carry the hosted zone ARN is **unconfirmed**, so
  document it as a console step.
- **WAF web ACL** `aws-resume-edge` (`scope = "CLOUDFRONT"`, us-east-1, main
  stack): default action Allow, plus at most two individual rules (no rule
  groups on Free, 5-rule limit):
  1. Rate-based rule on `/api/*` per source IP (for example 30 requests per
     5 minutes) → Block.
  2. Rate-based rule on everything per source IP (for example 1,000 per
     5 minutes) → Block.
  Blocked requests don't count against the plan allowance. Exact minimum
  limits and windows are to be checked when writing the Terraform. Use the
  free sampled requests in the console for forensics; WAF logging to S3 is
  billed separately, so it stays off.
  **Limits of per-IP rules (SEC-019e):** an attacker with one IPv6 /64 has
  2^64 source addresses, so these rules slow down casual single-source
  floods but are **not** protection against a determined single attacker.
  Nothing in the cost ceiling depends on them. Also confirm in Phase 4 that
  the `/api/*` scope-down (a URI-path match) is allowed on Free; the feature
  table lists header- and regex-based filtering as Pro and above. If it
  isn't, keep only rule 2.
- **Caching guidance:** default behaviour uses the
  managed **`CachingOptimized`** policy, so query strings, cookies and headers
  stay out of the cache key and `?x=random` can't bypass the cache; gzip/Brotli
  on; `GET`/`HEAD` only. **Resume PDF ≤ 300 KB.**
- **Fixed file names + invalidation, no fingerprinting (owner decision
  2026-12-01).** Assets keep fixed names (`index.html`, `app.js`,
  `styles.css`, `resume.pdf`, …). On every deploy the frontend pipeline
  invalidates exactly the paths it changed (the keys `aws s3 sync` reports
  as uploaded or deleted). The first 1,000 invalidation paths a month are
  free, and a deploy touches a handful. The frontend role already has
  `cloudfront:CreateInvalidation` on this distribution. `/` needs no
  separate invalidation, because the allow-list function rewrites it to
  `/index.html` before the cache lookup. `Cache-Control` set on upload:

  | Files | `Cache-Control` | Why |
  |---|---|---|
  | HTML, CSS, JS | `public, max-age=300, s-maxage=86400` | Browsers re-check after 5 minutes, so a deploy is visible quickly and HTML never runs for long against a stale CSS/JS file. CloudFront keeps them for a day (`s-maxage`), and the deploy's invalidation clears the edge at once |
  | `resume.pdf`, images, `favicon.ico` | `public, max-age=86400` | Change rarely; a day's browser staleness is fine; the invalidation clears the edge |

  No `immutable` anywhere, because names are reused. With this, the path
  allow-list (§5) only changes when a **new file** is added, not on every
  CSS/JS edit. (The previous plan, fingerprinted `immutable` names, would
  have needed an infra PR before every frontend deploy.) With no overage,
  caching protects the Free plan's allowance and the site's speed rather
  than the bill.

### 2a. Wildcard DNS alias (SEC-017, owner decision 2026-12-01)

Route 53 queries to alias records pointing at CloudFront are free; NXDOMAIN
and other non-alias queries bill (about $0.40/M once the zone leaves the
plan's 1M/month allowance). A random-subdomain flood (`a1.<domain>`,
`a2.<domain>`, …) gets past resolver caches and lands on Route 53 as billed
NXDOMAIN queries. Following AWS's DDoS-resiliency guidance for NXDOMAIN cost
protection:

- **Records:** add alias A and AAAA `*.<domain>` → the distribution, next to
  the apex and `www` aliases (all gated by `edge_plan_active`). Explicit
  records (ACM validation CNAMEs, CAA, `www`) still take precedence over the
  wildcard, and the wildcard doesn't match the apex. That's 2 more records,
  well under the plan's 50.
- **Certificate:** the ACM certificate covers `<domain>` and `*.<domain>`
  (the wildcard also covers `www`). Still one apex domain, so it fits the
  plan's "one apex domain" rule. DNS validation is unchanged.
- **Distribution alternate domain names:** `<domain>`, `www.<domain>` and
  `*.<domain>`. Without the wildcard name, random hosts would fail TLS
  (no matching name) rather than reach a clean 404. With it, they complete
  TLS on the plan (no overage) and hit the same behaviours.
- **The path allow-list still applies,** and it now also checks the `Host`
  header: only `<domain>` and `www.<domain>` are served; any other host gets
  the edge 404 (§5). So random subdomains don't serve duplicate copies of the
  site and never reach S3. `/api/*` on a random host still reaches only the
  concurrency-capped counter.
- **Residual:** a flood of *other* query types (for example TXT or MX on a
  random name) is not an alias answer and still bills once the zone exceeds
  the plan's allowance. That is narrower and less likely; the billing alarm
  is the backstop. HSTS `includeSubDomains` already fits this setup.

### 3. Reserved concurrency (SEC-010)

- `aws-resume-visitor-counter`: `reserved_concurrent_executions = 2`, set by
  the infra pipeline. The backend deploy role doesn't get
  `lambda:PutFunctionConcurrency`. The apply role can't delete it, and a CI
  policy check fails any plan where the value isn't 2 (ADR-0009 §3/§3a,
  SEC-012).
- **Account quota (SEC-019d):** reserving 2 needs the account's
  `ConcurrentExecutions` ≥ 102 (Lambda keeps 100 unreserved). The owner
  confirmed the account limit is **1,000** (`aws lambda
  get-account-settings`), so this is satisfied.
- **RPS cap:** Lambda also enforces a per-function requests-per-second limit
  of **10× concurrency**, so the counter tops out at about **20 RPS**
  (SEC-019a). That, not duration, sets the worst-case bill below.
- When saturated, the Function URL returns 429 and the function isn't
  invoked. The frontend shows the page without the count.
- The same recommendation stands for `tf_pr_bot` (cross-project task), with
  SEC-010's "account-shared resources" note (OIDC provider, CloudTrail,
  budget, billing alarm).

### 4. Security headers without a custom headers policy

The Free plan includes managed response-headers policies only, so the custom
CSP / `Permissions-Policy` / HSTS policy planned under SEC-009 can't be
attached. Options:

| Option | Pros | Cons |
|---|---|---|
| **CloudFront Function (viewer response)** `aws-resume-security-headers` that sets HSTS, CSP, `Permissions-Policy`, `X-Content-Type-Options`, `X-Frame-Options`, `Referrer-Policy` | Included in the Free plan. ~20 lines of JS in `infra/`, reviewed and deployed by the infra pipeline. Name-based ARN, so the apply role can be scoped to `function/aws-resume-*` | One more small piece of code. Must not be shared with another distribution (plan rule) |
| CSP in an HTML `<meta>` tag + managed `SecurityHeadersPolicy` | No code at the edge | `frame-ancestors` doesn't work in `<meta>`. No `Permissions-Policy` |
| Pro plan | Custom headers policy (and probably access logs) | A monthly fee (price not verified here) for one header |

**Chosen: the CloudFront Function**, attached to both behaviours, with no
response-headers policy. The header values are the ones already in PLAN.md
(SEC-009).

**Implementation note (SEC-016):** viewer-response functions don't run on
origin responses with status ≥ 400, and AWS doesn't document that they run
on a response *generated* by a viewer-request function. So the full header
set is defined once, as a shared constant used by both functions: the
path allow-list function (§5) builds its 404 with all the headers and an
inline body (custom error pages don't apply to function-generated
responses), and the Lambda handler covers its own errors (§1). The Phase 3/4
tests include `curl -I` on an edge 404, a handler 405 and a 429.

### 5. Unknown paths: 404 at the edge (owner decision 2026-12-01)

Every made-up path (`/x1`, `/x2`, …) is a cache miss that CloudFront forwards
to S3, and S3 bills those GETs. To stop that, a second CloudFront Function,
`aws-resume-path-allowlist` (**viewer request**, default `/*` behaviour
only), checks the URI against an **exact allow-list** of the site's files and
returns a small `404` generated at the edge for anything else. The request
never reaches the cache or S3.

- **List:** `/`, `/index.html`, `/404.html`, `/resume.pdf`, `/favicon.ico`,
  and the site's CSS/JS/image files by their fixed names (`/app.js`,
  `/styles.css`, …; no fingerprinting, §2). `/` is rewritten to
  `/index.html` in the same function.
- **Host check (§2a):** the function first checks the `Host` header; only
  `<domain>` and `www.<domain>` pass. Any other host (a random subdomain
  matched by the wildcard alias) gets the edge 404.
- **Implementation rules so it stays fail-closed (SEC-018):**
  - Compare the **raw** `event.request.uri` exactly. No
    `decodeURIComponent`, lowercasing or normalising before the comparison,
    so `/index%2Ehtml`, `/Index.html`, `/index.html/`, `//index.html` and
    `/a/../index.html` all get the 404 rather than each becoming its own
    cache key and S3 GET.
  - Rewrite `/` → `/index.html` only for exactly `/`.
  - Look up with an object (`ALLOWED[uri] === true`), never `indexOf` on a
    joined string (substring matches).
  - Return the generated 404 with the full header set (SEC-016, §4).
  - Unit-test with the CloudFront `test-function` API, using the variants
    above.
  - The frontend "file not on the list" check runs in a job **without** AWS
    credentials.
- **Not a pattern:** a prefix or regex (e.g. `/assets/*`) would let an
  attacker generate unlimited matching misses. Exact names only.
- **Query strings** don't matter: `CachingOptimized` leaves them out of the
  cache key, so `/index.html?x=random` is a cache hit.
- **`/api/*`** is a separate behaviour and is untouched. The Function URL
  handler already returns 404/405 for anything except `POST /api/visits`.
- **Cost:** CloudFront Functions are included in the Free plan, so a flood
  of unknown paths costs $0.
- **Trade-off (cross-pipeline coupling):** the list lives in `infra/`, so
  adding a **new** file to the site also needs an infra PR first. Editing an
  existing file doesn't, because names are fixed (§2). That's acceptable for
  a site with a handful of files, and the frontend pipeline fails its build
  if it would upload a file that isn't on the list, so the two can't drift
  silently.
- **Not an option on Free:** a CloudFront KeyValueStore updated by the
  frontend pipeline would remove the coupling, but the plan feature table
  lists the edge key-value store for **Pro and above** only. Revisit only if
  the plan tier ever changes.
- **Test (Phase 4):** a known path returns 200, an unknown path returns the
  edge 404 (with security headers) with no S3 request in the S3 metrics, `/`
  serves the index, a random subdomain returns the edge 404, and the
  SEC-018 encoding variants return 404.

### 6. Detection and the manual runbook (no brake)

No brake Lambda and no brake topic. Alarms go to the existing
`aws-resume-alerts` topic (email):

| Alarm | Signal | Owner |
|---|---|---|
| Lambda `Throttles > 0` (already planned) | Counter at its concurrency cap: the abuse signal for `/api/*` | infra |
| `aws-resume-cf-requests` CloudFront `Requests` > 15,000 per 5 min | Flood on the static site (eats the plan allowance; unknown paths are already 404s at the edge) | infra |
| `aws-resume-bootstrap-billing` `EstimatedCharges` > $10 (account-wide, us-east-1) | Backstop for anything else that bills. Uses its own `aws-resume-bootstrap-billing-alerts` topic so the apply role can't delete either (ADR-0009 denies `aws-resume-bootstrap-*`). Needs "Receive CloudWatch billing alerts" turned on once | **bootstrap** |
| EventBridge rule `aws-resume-bootstrap-edge-guard` (not a CloudWatch alarm) | Any CloudFront `CreateDistribution*`, WAF `CreateWebACL`, Lambda `AddPermission*`/`PutFunctionConcurrency*`/`DeleteFunctionConcurrency*` → `aws-resume-bootstrap-security-alerts` topic (ADR-0009 §3a, SEC-012) | **bootstrap** |
| Weekly "still on FREE" check (scheduled GitHub Actions job, not an alarm) | Distribution no longer on an active `FREE` subscription (§2, SEC-013) | infra pipeline (main-only plan identity) |

Runbook `docs/runbooks/abuse.md` (break-glass; reconciled afterwards by a
`workflow_dispatch` infra apply):

1. `/api/*` flood: `aws lambda put-function-concurrency --function-name
   aws-resume-visitor-counter --reserved-concurrent-executions 0`. Every call
   then gets a 429 without invoking, so Lambda spend stops. Optionally tighten
   the WAF rate rule through a normal PR.
2. Static flood: nothing to do for CloudFront cost. Watch S3 request charges
   in Cost Explorer (filter `Project=aws-resume`); if they climb, disable the
   distribution.
3. Open an AWS Support billing case if anything did bill. Note the event in
   PLAN.md.
4. Reset through CI: the next infra apply restores concurrency 2 (drift).

### Honest worst case

Assumptions: owner's legacy account; Lambda arm64 128 MB at $0.20 per million
requests and about $0.0000133 per GB-second (from earlier pricing checks, not
re-verified today); free tiers already used. Corrected 2026-12-01
(SEC-019a): the cap is Lambda's per-function RPS limit of 10× concurrency,
so **≈ 20 RPS** for concurrency 2. Call duration no longer matters at this
cap.

| Scenario | Outcome | Cost |
|---|---|---|
| Direct Function URL flood, any rate | 403 at the URL auth layer, function never invoked | **$0** (very likely; AWS doesn't state it. Phase 3 test: the `Invocations` metric stays 0 and no new log streams appear, SEC-019b) |
| CloudFront flood on the PDF or site, any rate | Served from cache. WAF blocks single-IP floods. Beyond 1M requests / 100 GB the plan may later degrade delivery | **$0 CloudFront** (no overage, confirmed). The site may get slower in later months if it continues |
| Distributed `/api/*` flood that evades the per-IP WAF rule | Lambda capped at 2 concurrent and **≈ 20 RPS** (10× concurrency): ≈ 1.7M invocations/day, the rest 429 (not invoked). DynamoDB capped at 1 WCU (handler catches the throttle, returns 503, logs nothing) | **≈ $0.35–0.45/day** (≈ $0.35 requests + a few cents of duration) if saturated 24/7, so **≈ $11–14/month theoretical maximum** (corrected from $55–110, SEC-019a). Throttle alarm emails within minutes; runbook step 1 takes it to $0 |
| Random-path flood (`/x1`, `/x2`, …) on the default behaviour | The path allow-list function (§5) returns a 404 at the edge. Nothing reaches the cache or S3 | **$0** (CloudFront Functions included in the plan) |
| Random-subdomain DNS flood (`a1.<domain>`, …) | Answered by the free wildcard alias (§2a); the HTTPS request, if any, gets the edge 404 by `Host` | **$0** for A/AAAA queries. Other query types on random names still bill once the zone passes the plan's 1M/month allowance (residual, unbounded but unlikely; billing alarm backstop) |
| CloudWatch Logs from a flood | Lambda JSON logging with system log level WARN (drops START/END/REPORT lines, **verify in Phase 3**); handler logs only unexpected errors | ≈ $0. If misconfigured, a few dollars a month at the 20 RPS cap |

So: **no uncapped per-request bill remains in the HTTP request path.**
CloudFront can't overcharge, the direct Lambda path can't be invoked, and
the Lambda bill is capped by concurrency at roughly $0.35–0.45/day with an
alarm on it. DNS is covered for A/AAAA by the wildcard alias; other DNS
query types are a narrow residual (§2a). This assumes the apply role
hasn't reopened a path, which ADR-0009's SEC-012 guards address.
Cache-busting random paths are answered at the edge by the path allow-list
(§5), so they don't reach S3 either. The price of all this is that sustained abuse **degrades** the
site (429s on the counter, slower delivery), which is the intended trade.

## Consequences

- **Security:** The SEC-004 direct-path gap is closed by construction, not
  by detection. No brake role, so no privileged runtime component (the
  brake role ADR-0009's earlier draft listed as a residual no longer exists)
  and no deliberate-self-DoS lever. New surface: a WAF
  web ACL, two CloudFront Functions (security headers, path allow-list) and a pricing-plan subscription. The
  subscription is outside CI's reach. The apply role gets an explicit deny on
  creating or updating a Function URL with `lambda:FunctionUrlAuthType =
  NONE`, and on `AddPermission` to any principal but CloudFront,
  `DeleteFunctionConcurrency` and Lambda@Edge (`EnableReplication*`), so CI
  can't make the counter public or uncapped through the obvious routes
  (ADR-0009, SEC-012). SEC-009's
  `execute-api` source-ARN rule becomes "invoke only from this distribution".
  The empty-body-hash header also stops other sites driving the counter from
  visitors' browsers.
- **Cost:** about $1.25/month expected (domain only; the hosted zone fee moves
  into the plan). CloudFront, WAF and CloudFront Functions $0 under the plan.
  Worst case as above.
- **Bootstrap:** turn on CloudWatch billing alerts; create the billing alarm
  and its own topic, plus the security-alerts topic and edge-guard rule
  (ADR-0009 §3a). The subscription is no longer here.
- **`infra/edge-plan/` (new root, admin-run):** the Free-plan subscription
  only; state key `aws_resume/edge-plan/terraform.tfstate`; runs after the
  first main apply and before `edge_plan_active = true`; destroyed after the
  alias records are gone and before the main stack (§2 build/teardown
  order). Hosted zone attached in the console.
- **Infra pipeline:** creates the Function URL, the Lambda OAC, both
  resource-policy statements, reserved concurrency, the WAF web ACL, **both**
  CloudFront Functions (security headers, path allow-list), the
  managed-policy behaviours, the alarms and, once `edge_plan_active = true`,
  the apex, `www` and wildcard alias records. `prevent_destroy` on the
  distribution and web ACL. No `infra/brake/` code. Runs Semgrep and the
  `test-function` unit tests on both CloudFront Functions' JS, and the
  reserved-concurrency conftest check, in credential-free jobs. A weekly
  scheduled job (main-only plan identity) checks the Free subscription. Keeps a `workflow_dispatch` trigger to reconcile after
  a break-glass action. Apply-role permissions change as described in
  ADR-0009 (no `apigateway:*`; add `lambda:*FunctionUrlConfig`,
  `lambda:PutFunctionConcurrency`, `wafv2:*` on `aws-resume-*` web ACLs,
  `cloudfront:*Function*` on `function/aws-resume-*`). Plan-role reads change
  as described in ADR-0008.
- **Backend pipeline:** unchanged role and steps. The handler now accepts
  only `POST /api/visits` with an empty body, returns 405/404 otherwise,
  catches DynamoDB throttling and returns 503 without logging, and never logs
  the event.
- **Frontend pipeline:** the page calls `fetch("/api/visits", {method:
  "POST", headers: {"x-amz-content-sha256": "<empty hash>"}})` and renders the
  count with `textContent`/`Number()`, or nothing on error. Uploads fixed
  file names with `Cache-Control` per file type (§2), then runs
  `cloudfront create-invalidation` for exactly the changed paths. CI checks
  the PDF is ≤ 300 KB and, in a credential-free job, that every file is on
  the allow-list. No new IAM permission needed.
- **Teardown/rebuild:** follow the §2 teardown order (aliases off and
  `prevent_destroy` removed → `edge-plan` destroy → main stack → bootstrap
  last). A rebuild follows the §2 build order and creates a new distribution
  and web ACL, so `edge-plan` runs again (eligibility may be affected by past
  abuse).

Sources: [CloudFront flat-rate pricing plans (allowances, overage, bundled features, unsupported features, quotas)](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/flat-rate-pricing-plan.html);
[CloudFront flat-rate plans API announcement](https://aws.amazon.com/about-aws/whats-new/2026/09/cloudfront-flat-rate-pricing-plans-api/);
[`aws_pricingplanmanager_subscription` (Pulumi registry, bridged from the Terraform AWS provider)](https://www.pulumi.com/registry/packages/aws/api-docs/pricingplanmanager/subscription/);
[Restrict access to a Lambda function URL origin (OAC, `x-amz-content-sha256`)](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-lambda.html);
[Control access to Lambda function URLs (`InvokeFunctionUrl` + `InvokeFunction`, 403, condition keys)](https://docs.aws.amazon.com/lambda/latest/dg/urls-auth.html);
[Third-party note that unauthorised Function URL calls aren't billed](https://dev.to/andrii-shykhov/aws-lambda-url-invocations-with-iam-authentication-and-throttling-limits-1ll7);
[Lambda concurrency](https://docs.aws.amazon.com/lambda/latest/dg/lambda-concurrency.html);
findings in the [design security review, SEC-004/SEC-010](../../security/design-review-2026-10-28.md).
