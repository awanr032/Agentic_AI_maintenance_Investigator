variable "aws_region" {
  description = "AWS region to deploy into. us-east-1 has the broadest free-tier service availability."
  type        = string
  default     = "us-east-1"
}

variable "deepseek_api_key" {
  description = <<-EOT
    The real DeepSeek API key. Passed in at apply-time (TF_VAR_deepseek_api_key env var
    or a gitignored terraform.tfvars) so it never appears in a .tf file that could be
    committed. Terraform still writes it into terraform.tfstate in plaintext (this is
    normal for any provider-managed secret resource) — that's why terraform.tfstate* is
    gitignored below, same reasoning as .env for the local app.
  EOT
  type        = string
  sensitive   = true
}

# ---------------------------------------------------------------------------
# Security controls (see docs/threat-model-stride.md). Each one is named after
# the STRIDE threat it mitigates so the threat model and the code stay linked.
# ---------------------------------------------------------------------------

variable "api_throttle_rate_limit" {
  description = "[DoS] Steady-state requests/second allowed on the public /ask API before API Gateway returns 429."
  type        = number
  default     = 2
}

variable "api_throttle_burst_limit" {
  description = "[DoS] Short burst of requests allowed on the public /ask API above the steady rate."
  type        = number
  default     = 5
}

variable "lambda_reserved_concurrency" {
  description = <<-EOT
    [DoS] Max concurrent executions per agent Lambda. null = unreserved (only bounded by the
    account-wide limit). Leave null while the account limit is still the new-account
    default of 10 (AWS refuses reservations that leave < 10 unreserved); set to e.g. 2
    once AWS raises the account limit, so a flood of requests cannot run up DeepSeek spend.
  EOT
  type        = number
  default     = null
}

variable "log_retention_days" {
  description = "[Repudiation / Information disclosure] How long Lambda and API access logs are kept."
  type        = number
  default     = 30
}

variable "cors_allowed_origins" {
  description = <<-EOT
    [Spoofing] Browser origins allowed to call the /ask API. Empty list = only the project's own
    S3 website (computed in query_agent_api.tf). Add e.g. a CloudFront domain here if you put
    one in front of the site.
  EOT
  type        = list(string)
  default     = []
}

variable "monthly_budget_usd" {
  description = "[DoS / cost] Monthly AWS spend that triggers a budget alert email."
  type        = number
  default     = 10
}

variable "budget_alert_email" {
  description = "[DoS / cost] Email address for AWS budget alerts. Empty = no budget is created. Set it in the gitignored terraform.tfvars, not here."
  type        = string
  default     = ""
}
