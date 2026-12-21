terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "aws" {
  region = var.aws_region
  # No access keys here — the AWS provider uses the same credential chain as the
  # aws CLI (the ~/.aws/credentials file written by `aws configure`), so whatever
  # already authenticates `aws sts get-caller-identity` authenticates Terraform too.
}

# ---------------------------------------------------------------------------
# Secret: the DeepSeek API key, stored in SSM Parameter Store as a SecureString
# (encrypted at rest with the AWS-managed KMS key), not as a plaintext Lambda
# environment variable. lambda_handler.py reads this by name at cold start.
# ---------------------------------------------------------------------------
resource "aws_ssm_parameter" "deepseek_api_key" {
  name        = "/agentic-ai-maintenance-investigator/deepseek-api-key"
  description = "DeepSeek API key used by the Extraction Agent Lambda"
  type        = "SecureString"
  value       = var.deepseek_api_key
}

# ---------------------------------------------------------------------------
# IAM: the role Lambda assumes when it runs, plus exactly two permissions —
# write CloudWatch logs, and read this one SSM parameter. Least privilege:
# this role can't touch any other AWS resource in the account.
# ---------------------------------------------------------------------------
resource "aws_iam_role" "lambda_exec" {
  name = "agentic-ai-extraction-lambda-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "basic_execution" {
  role       = aws_iam_role.lambda_exec.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "read_deepseek_param" {
  name = "read-deepseek-api-key-param"
  role = aws_iam_role.lambda_exec.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "ssm:GetParameter"
      Resource = aws_ssm_parameter.deepseek_api_key.arn
    }]
  })
}

# ---------------------------------------------------------------------------
# The Lambda function itself. filename points at the zip we built by hand
# (infra/lambda_build/build.zip); source_code_hash tells Terraform to redeploy
# whenever that zip's contents change.
# ---------------------------------------------------------------------------
resource "aws_lambda_function" "extraction_agent" {
  function_name = "agentic-ai-extraction-agent"
  role          = aws_iam_role.lambda_exec.arn
  handler       = "lambda_handler.handler"
  runtime       = "python3.12"
  timeout       = 30
  memory_size   = 512

  # [DoS] null while the account-wide limit is still the new-account default
  # of 10 (AWS refuses reservations that would leave < 10 unreserved); set
  # var.lambda_reserved_concurrency once AWS raises the account limit.
  reserved_concurrent_executions = var.lambda_reserved_concurrency

  # [Repudiation] Logs go to a log group this config owns, with a retention
  # period, instead of the auto-created /aws/lambda/... group that keeps logs
  # forever.
  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.extraction_agent.name
  }

  filename         = "${path.module}/../lambda_build/build.zip"
  source_code_hash = filebase64sha256("${path.module}/../lambda_build/build.zip")

  environment {
    variables = {
      DEEPSEEK_API_KEY_PARAM = aws_ssm_parameter.deepseek_api_key.name
    }
  }
}

resource "aws_cloudwatch_log_group" "extraction_agent" {
  name              = "/agentic-ai-maintenance-investigator/lambda/extraction-agent"
  retention_in_days = var.log_retention_days
}

# ---------------------------------------------------------------------------
# Function URL: [Spoofing / DoS] AWS_IAM, not NONE. Previously anyone on the
# internet could call this and spend DeepSeek credit. Now only a caller with
# AWS credentials allowed lambda:InvokeFunctionUrl on this function (that
# means you, via a SigV4-signed request) can use it. Direct invocation
# (`aws lambda invoke`), the documented reliable path, is unaffected. The old
# aws_lambda_permission granting principal "*" has been removed; Terraform
# deletes it on the next apply.
# ---------------------------------------------------------------------------
resource "aws_lambda_function_url" "extraction_url" {
  function_name      = aws_lambda_function.extraction_agent.function_name
  authorization_type = "AWS_IAM"
}

output "function_url" {
  value       = aws_lambda_function_url.extraction_url.function_url
  description = "POST {\"text\": \"...\"} here (SigV4-signed, AWS_IAM auth) to run the Extraction Agent"
}

output "lambda_function_name" {
  value = aws_lambda_function.extraction_agent.function_name
}
