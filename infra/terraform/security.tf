# Account-level controls from docs/threat-model-stride.md that don't belong to
# a single agent.

# [DoS / cost] Email alert when actual monthly AWS spend crosses 80% of the
# budget, and when the forecast crosses 100%. This covers AWS spend (Lambda,
# API Gateway, S3, logs) only. DeepSeek bills separately, so also set a spend
# limit or low-balance alert in the DeepSeek console. Created only when
# var.budget_alert_email is set (in the gitignored terraform.tfvars).
resource "aws_budgets_budget" "monthly" {
  count        = var.budget_alert_email == "" ? 0 : 1
  name         = "agentic-ai-maintenance-investigator-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.budget_alert_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.budget_alert_email]
  }
}
