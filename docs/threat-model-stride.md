# Threat model (STRIDE): deployed Maintenance Investigator

**Scope:** what `infra/terraform/` deploys to AWS: the three agent Lambdas, the public
"Ask The Investigator" page and API, the S3 data store, the DeepSeek key in SSM, plus the
developer workstation and build process that produce that deployment. Local batch runs
(`scripts/`) are only in scope where they share these assets.

**Method:** STRIDE per element. For each component and data flow, ask whether an attacker could
**S**poof an identity, **T**amper with data or code, **R**epudiate an action (deny it, with no
record), cause **I**nformation disclosure, cause **D**enial of service (including running up
your bill, which for a metered LLM API is the most likely attack), or gain **E**levation of
privilege.

**Status key:** ✅ done (already in place, or added with this threat model), 🔶 recommended
(not done yet, needs a decision or a manual step), ➖ accepted (deliberately not mitigated, with
the reason given).

---

## 1. System and data flows

```mermaid
flowchart LR
  U([Anonymous visitor]) -- "1 HTTP GET" --> WEB[S3 static website<br/>index.html]
  U -- "2 HTTPS POST /ask" --> APIGW[API Gateway HTTP API<br/>throttled, access-logged]
  APIGW -- "3 invoke" --> QL[Query Agent Lambda]
  DEV([Developer]) -- "4 aws lambda invoke / SigV4" --> EL[Extraction Agent Lambda]
  DEV -- "4 aws lambda invoke / SigV4" --> PL[Pattern Agent Lambda]
  DEV -- "4 SigV4" --> QL
  QL -- "5 GetObject/List (read-only)" --> S3[(S3 store bucket<br/>private, versioned)]
  PL -- "5 GetObject/List + PutObject patterns/*" --> S3
  QL & EL & PL -- "6 GetParameter" --> SSM[(SSM SecureString<br/>DeepSeek key)]
  QL & EL & PL -- "7 HTTPS prompts + data" --> DS([DeepSeek API])
  QL & EL & PL -- "8 logs" --> CW[(CloudWatch Logs<br/>30-day retention)]
  DEV -- "9 terraform apply, build.zip,<br/>migrate_store_to_s3.py" --> AWS{{AWS account}}
```

### Trust boundaries

| # | Boundary | Why it matters |
|---|---|---|
| TB1 | Internet → API Gateway / S3 website | Anyone can send anything. Every byte arriving here is untrusted. |
| TB2 | Lambda → LLM (prompt) and LLM → Lambda (response) | The model can be steered by text inside the prompt (prompt injection), so its output is untrusted too. |
| TB3 | AWS account → DeepSeek (third party) | Prompts and corpus records leave your account. |
| TB4 | Developer workstation → AWS | Holds admin AWS credentials, `terraform.tfstate` (contains the key in plain text), and builds the code that gets deployed. |

### Assets

| Asset | Why it's valuable |
|---|---|
| DeepSeek API key | Direct financial loss if stolen or abused. |
| AWS account and billing | Lambda, API Gateway, S3 and logs are all metered. |
| Validated corpus and `patterns/findings.json` in S3 | Integrity: wrong findings undermine the project's main claim of grounded, trustworthy output. |
| Public demo page | Reputation: it is a portfolio piece with your name on it. |
| Logs | Needed to investigate abuse; could leak data if they held user input. |

---

## 2. STRIDE analysis

Risk = likelihood × impact for this deployment as it stood before these changes (H/M/L).

### 2.1 Public API (API Gateway `POST /ask`) and Query Agent Lambda (TB1, TB2)

| STRIDE | Threat | Risk | Mitigation | Status | Where |
|---|---|---|---|---|---|
| **S** | Another website embeds your API in its own page, so its visitors' browsers spend your DeepSeek credit. | M | CORS limited to the project's own website origin (was `*`). This is a browser-only control: scripts ignore CORS, which is why throttling below is the real limit. | ✅ | `query_agent_api.tf`, `var.cors_allowed_origins` |
| **S** | No caller identity: anyone can call it. | ➖ | Accepted. It is a public demo by design. Cost exposure is bounded by the **D** controls below instead of by authentication. If the demo ever serves non-public data, add a JWT authorizer (e.g. Cognito) or an API key with a usage plan. | ➖ | |
| **T** | **Prompt injection**: the question tells the model to ignore its rules, role-play, write arbitrary text, or reveal its prompt. Your branded page then displays the result. | H | The question is fenced in `<question>` tags, and any tags inside it are neutralised so it can't close the fence early. The system prompt says fenced text is data, the agent answers only corpus questions, and it never reveals the prompt. The answer is capped at 1,500 characters. The tools are read-only and deterministic, so injection can't change data. The page escapes all output, so injected HTML/JS doesn't run. | ✅ | `src/query_agent.py` (`_wrap_untrusted_question`, `SYSTEM_PROMPT`, `MAX_ANSWER_CHARS`), `infra/web/index.html` (`escapeHtml`) |
| **T** | Injected model asks a tool for `top_n=1000000` to inflate output size and token cost. | M | Tool arguments validated and `top_n` capped at 50 in both agents. Arguments that aren't a JSON object are rejected. | ✅ | `src/query_agent.py`, `src/pattern_agent.py` `_execute_tool_call` |
| **T** | Malformed request body (non-JSON, array, number instead of string, base64) crashes the handler. | L | `_parse_payload` validates shape and type and returns a 400. A request is checked before any key or LLM work happens. | ✅ | `infra/lambda_build_query/lambda_handler.py` |
| **T** | "Evidence-checked" badge trusted for more than it verifies. | M | Documented limit: `_verify_grounded` checks numbers only, not wording. Consider renaming the badge "Numbers verified". | 🔶 | `infra/web/index.html` |
| **R** | Abuse or a cost spike with no record of who did it or when. | M | API Gateway access log per request (source IP, user agent, status, latency). A Lambda audit line per request (request id, IP, outcome, input length + 16-char SHA-256, no raw text). Both kept 30 days. | ✅ | `query_agent_api.tf` `access_log_settings`, handler `_audit` |
| **I** | Stack traces or internal errors returned to callers. | L | Generic error bodies. Details go only to CloudWatch. | ✅ | handlers |
| **I** | Model reveals system prompt and tool schemas. | L | Prompt rule. Low impact: nothing secret is in the prompt (keep it that way). | ✅ | `SYSTEM_PROMPT` |
| **I** | Logs keep what users typed indefinitely (users may type personal data). | M | Only length and hash are logged. Log groups have retention (30 days by default). | ✅ | handlers, `var.log_retention_days` |
| **D** | Request flood or long-running scripts burn DeepSeek credit and Lambda time (up to 8 LLM turns per request). | **H** | Stage throttling: 2 req/s, burst 5 (adjustable). Excess requests get 429 before reaching Lambda. Question capped at 500 characters. Tool output capped. Optional reserved concurrency per Lambda once the account limit allows it. AWS budget alert (optional). | ✅ / 🔶 | `query_agent_api.tf`, `var.api_throttle_*`, `var.lambda_reserved_concurrency`, `security.tf` |
| **D** | DeepSeek spend itself isn't seen by AWS Budgets. | H | Set a spend limit or low-balance alert **in the DeepSeek console**. Optionally keep a small prepaid balance only. | 🔶 manual | |
| **D** | Volumetric/bot traffic beyond simple rate limits. | L | Add AWS WAF with a rate-based rule if traffic grows. Not worth the cost for a demo today. | 🔶 | |
| **E** | Compromised or injected Query Agent alters the corpus. | M | Query role is now **read-only** on the store (`s3:PutObject` removed). Its own role is separate from the other agents' roles. | ✅ | `query_agent.tf` |

### 2.2 Extraction and Pattern Agent Lambdas (Function URLs)

| STRIDE | Threat | Risk | Mitigation | Status | Where |
|---|---|---|---|---|---|
| **S** | Anyone on the internet can call the Function URLs (`authorization_type = NONE` + permission for principal `*`). | **H** | All three Function URLs switched to `AWS_IAM`, and the public `*` invoke permissions are removed. Only SigV4-signed calls from your AWS identity work. `aws lambda invoke`, already the documented path, is unchanged. | ✅ | `main.tf`, `pattern_agent.tf`, `query_agent.tf` |
| **T** | Anyone can trigger Pattern Agent, which **overwrites `patterns/findings.json`**. | **H** | No longer public (above). Pattern role can write **only** `patterns/*`. S3 versioning keeps every previous copy for 90 days, so you can roll back. The audit line records which request wrote it. | ✅ | `pattern_agent.tf`, `store.tf`, pattern handler |
| **T** | `num_candidates: true` passes as integer 1 (bool is an int in Python). | L | Booleans rejected explicitly. | ✅ | pattern handler |
| **R** | Who ran a pattern job, and when? | M | Audit line with request id, caller, parameters and number of findings written. | ✅ | pattern handler |
| **D** | 50-candidate, 90-second pattern runs triggered repeatedly. | H | No longer public. Optional reserved concurrency. | ✅ / 🔶 | |
| **E** | Extraction role reaches S3. | L | It never had S3 access: logs + one SSM parameter only. | ✅ | `main.tf` |

### 2.3 S3 store bucket (validated corpus, findings)

| STRIDE | Threat | Risk | Mitigation | Status | Where |
|---|---|---|---|---|---|
| **S** | Anonymous reads or writes. | L | Public access block: all four flags on. Only Lambda roles and your admin identity have access. | ✅ | `store.tf` |
| **T** | Accidental or malicious overwrite or delete. | M | Versioning (old versions expire after 90 days). Writes are scoped per role (above). | ✅ | `store.tf` |
| **T / I** | Plain-HTTP access to the bucket API. | L | Bucket policy denies requests where `aws:SecureTransport` is false. | ✅ | `store.tf` |
| **I** | Data at rest readable if storage is exposed. | L | SSE-S3 (AES-256) stated explicitly. Use SSE-KMS with a customer key only if the data ever becomes sensitive. | ✅ | `store.tf` |
| **R** | Who changed an object? | L | Enable CloudTrail data events for this bucket if you ever need object-level attribution (small extra cost). | 🔶 | |

### 2.4 Secrets: DeepSeek key, SSM, Terraform state (TB4)

| STRIDE | Threat | Risk | Mitigation | Status | Where |
|---|---|---|---|---|---|
| **I** | Key in code, git or Lambda env vars. | L | Key is an SSM SecureString read at cold start. `.env`, `*.tfvars` and `tfstate` are gitignored. Git history scanned: no keys found. | ✅ | `main.tf`, `.gitignore` |
| **I** | **`terraform.tfstate` holds the key in plain text** on the workstation (and in any backup or sync folder). | M | Move state to an S3 backend with encryption, versioning and a DynamoDB lock, restricted to your admin identity. Alternatively, create the parameter outside Terraform (`aws ssm put-parameter`) and reference it with a `data` source, so the key never enters state. | 🔶 | `main.tf` provider/backend |
| **I** | Key leaked via a log statement. | L | Handlers never log the key or the environment. Keep it that way in code review. | ✅ | |
| **E** | Any role can read the key. | L | `ssm:GetParameter` granted on that single parameter ARN, per role. | ✅ | `*_agent.tf` |
| **S** | Stolen workstation AWS keys = full account control. | M | Use IAM Identity Center (SSO) or short-lived credentials instead of long-lived access keys in `~/.aws/credentials`. Turn on MFA for the root user and IAM users. | 🔶 manual | |
| **R** | Who changed the infrastructure? | L | CloudTrail management events are on by default (90-day event history). Create a trail if you need longer. | ✅ / 🔶 | |

### 2.5 Third-party LLM: DeepSeek (TB3)

| STRIDE | Threat | Risk | Mitigation | Status |
|---|---|---|---|---|
| **I** | Prompts and corpus records sent to a third-party provider outside your account. | L (today) | Acceptable for the public MaintIE dataset. **Before using real company work orders**, review the provider's data-retention terms and jurisdiction, or switch provider (the code already supports Claude via `QUERY_PROVIDER`) or self-host. | ➖ / 🔶 |
| **T** | Provider returns malformed or malicious output. | L | All output is parsed and validated (JSON shape, allowed types, spans located in text, counts checked against tool results) before use. Escaped before display. | ✅ |
| **D** | Provider outage or rate limit. | L | Generic 502 to the caller. Batch runs are resumable. | ✅ |

### 2.6 Static website (S3 website endpoint)

| STRIDE | Threat | Risk | Mitigation | Status | Where |
|---|---|---|---|---|---|
| **T / S** | The page is served over **plain HTTP** (S3 website endpoints don't support HTTPS). On hostile Wi-Fi it can be altered in transit, e.g. to point at a phishing API. | M | Put CloudFront in front with HTTPS and an Origin Access Control, make the bucket private again, then add the CloudFront domain to `var.cors_allowed_origins`. Add a Content-Security-Policy via a CloudFront response-headers policy. | 🔶 | `web.tf` |
| **T** | XSS through API output. | L | Every dynamic value goes through `escapeHtml` before `innerHTML`. | ✅ | `index.html` |
| **I** | Bucket exposes more than the page. | L | Only `index.html` is uploaded. The policy allows `GetObject` only (no listing). Never put data in this bucket. | ✅ | `web.tf` |

### 2.7 Build and supply chain (TB4)

| STRIDE | Threat | Risk | Mitigation | Status |
|---|---|---|---|---|
| **T** | A compromised or unexpected dependency version is pulled into `build.zip` (`requirements.txt` uses `>=` only). | M | Pin exact versions (e.g. `pip-compile --generate-hashes`), install with `--require-hashes`, and run `pip-audit` before each build. | 🔶 |
| **T** | Stale or mismatched source copied into a Lambda package (it has already happened once: the `clear_cache` bug). | M | Script the build (one `make build` that copies `src/` fresh and zips it) so packages always match `src/`. | 🔶 |
| **E** | Deploys run with full admin credentials. | L | Acceptable for a solo project. If you add CI/CD, use GitHub OIDC → a scoped deploy role, never stored AWS keys. | ➖ |

---

## 3. Residual risk and next steps, by priority

1. **Set a DeepSeek spend limit** in the DeepSeek console (this is the largest remaining financial risk, and AWS can't enforce it).
2. **Set `budget_alert_email`** in `terraform.tfvars` so the AWS budget alarm is created.
3. **Move Terraform state off the laptop**, or take the key out of state (section 2.4).
4. **CloudFront + HTTPS** for the website (section 2.6).
5. **Pin dependencies and script the build** (section 2.7).
6. Once AWS raises the account concurrency limit, set **`lambda_reserved_concurrency`** (e.g. `2`).
7. Revisit this document **before any change in data sensitivity** (real work orders), before adding authentication or new endpoints, and before adding any write-capable tool to an agent.

## 4. Deploying these changes

1. Rebuild **all three** Lambda packages. Every handler changed, and `src/query_agent.py` and
   `src/pattern_agent.py` changed too, so re-copy `src/` into each `package/` before zipping.
2. Optional: add to `infra/terraform/terraform.tfvars` (gitignored):
   ```hcl
   budget_alert_email = "you@example.com"
   ```
3. `terraform plan`. Expect these changes:
   - **destroyed:** three `aws_lambda_permission ... public_url_invoke`;
   - **updated in place:** three Function URLs (`NONE` → `AWS_IAM`), three Lambdas (logging config, code), two IAM policies, the API and stage;
   - **created:** log groups, bucket versioning, lifecycle, encryption, TLS-only policy, and the budget if an email is set.
4. `terraform apply`. Then check:
   - the demo page still answers;
   - 10+ rapid requests to `/ask` return some `429`;
   - an unsigned `curl` to a Function URL now returns `403`;
   - new log lines appear under `/agentic-ai-maintenance-investigator/...`.
5. The old auto-created `/aws/lambda/agentic-ai-*` log groups keep their existing logs with no
   expiry. Delete them in the console once you no longer need them.
