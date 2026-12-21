# A real, public, browser-callable HTTP endpoint in front of the Query
# Agent Lambda -- separate from its Function URL (main.tf/query_agent.tf),
# which remains blocked by what looks like a new-AWS-account restriction
# on anonymous *Function URL* access specifically. API Gateway invokes
# Lambda through a different mechanism entirely (lambda:InvokeFunction via
# its own resource policy, granted below, rather than
# lambda:InvokeFunctionUrl) -- a different AWS feature, not just a
# different door into the same one, so it isn't expected to hit the same
# restriction. This is also the standard, production-grade way to expose
# a Lambda publicly, rather than relying on a bare Function URL long-term.
#
# HTTP API (API Gateway v2), not the older REST API type: simpler,
# cheaper, and its CORS support is one config block instead of manually
# wiring up an OPTIONS method -- needed here since a browser page will
# call this directly with fetch().

# [Spoofing] Only the project's own website may call this from a browser.
# Was "*" (any site could embed the endpoint and spend DeepSeek credit
# through visitors' browsers). CORS is a browser control only: curl/scripts
# ignore it, which is why the stage throttling below is the real DoS control.
locals {
  web_origin           = "http://${aws_s3_bucket_website_configuration.web.website_endpoint}"
  cors_allowed_origins = length(var.cors_allowed_origins) > 0 ? var.cors_allowed_origins : [local.web_origin]
}

resource "aws_apigatewayv2_api" "query_agent" {
  name          = "agentic-ai-query-agent-api"
  protocol_type = "HTTP"

  cors_configuration {
    allow_origins = local.cors_allowed_origins
    allow_methods = ["POST", "OPTIONS"]
    allow_headers = ["content-type"]
  }
}

resource "aws_apigatewayv2_integration" "query_agent" {
  api_id                 = aws_apigatewayv2_api.query_agent.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.query_agent.invoke_arn
  payload_format_version = "2.0"
}

resource "aws_apigatewayv2_route" "query_agent" {
  api_id    = aws_apigatewayv2_api.query_agent.id
  route_key = "POST /ask"
  target    = "integrations/${aws_apigatewayv2_integration.query_agent.id}"
}

resource "aws_cloudwatch_log_group" "query_agent_api_access" {
  name              = "/agentic-ai-maintenance-investigator/apigw/query-agent-access"
  retention_in_days = var.log_retention_days
}

resource "aws_apigatewayv2_stage" "query_agent" {
  api_id      = aws_apigatewayv2_api.query_agent.id
  name        = "$default"
  auto_deploy = true

  # [DoS] Hard cap on how fast anyone can call the agent, whoever they are.
  # Excess requests get HTTP 429 from API Gateway and never reach Lambda or
  # DeepSeek. Previously only the account-level default (10,000 req/s) applied.
  default_route_settings {
    throttling_rate_limit  = var.api_throttle_rate_limit
    throttling_burst_limit = var.api_throttle_burst_limit
  }

  # [Repudiation] One line per request: who called (source IP, user agent),
  # when, and the outcome. Lets you investigate abuse or a cost spike after
  # the fact. The request body (the question) is not logged here.
  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.query_agent_api_access.arn
    format = jsonencode({
      requestId          = "$context.requestId"
      requestTime        = "$context.requestTime"
      sourceIp           = "$context.identity.sourceIp"
      userAgent          = "$context.identity.userAgent"
      routeKey           = "$context.routeKey"
      status             = "$context.status"
      responseLength     = "$context.responseLength"
      integrationLatency = "$context.integrationLatency"
      integrationError   = "$context.integrationErrorMessage"
    })
  }
}

resource "aws_lambda_permission" "query_agent_apigw_invoke" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.query_agent.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.query_agent.execution_arn}/*/*"
}

output "query_agent_api_url" {
  value       = "${aws_apigatewayv2_api.query_agent.api_endpoint}/ask"
  description = "POST {\"question\": \"...\", \"split\": \"silver\"} here -- the real, public, browser-callable endpoint"
}
