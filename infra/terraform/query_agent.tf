# Query Agent Lambda: its own IAM role, separate from the Extraction
# Agent's (agentic-ai-extraction-lambda-role in main.tf) — least privilege
# means each function gets exactly the permissions IT needs, not the union
# of everything every Lambda in this project needs. Extraction never
# touches S3; Query Agent needs the DeepSeek key (like Extraction) PLUS
# read/write on the store bucket (unlike Extraction).

resource "aws_iam_role" "query_agent_lambda_exec" {
  name = "agentic-ai-query-agent-lambda-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "query_agent_basic_execution" {
  role       = aws_iam_role.query_agent_lambda_exec.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "query_agent_read_deepseek_param" {
  name = "read-deepseek-api-key-param"
  role = aws_iam_role.query_agent_lambda_exec.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "ssm:GetParameter"
      Resource = aws_ssm_parameter.deepseek_api_key.arn
    }]
  })
}

# [Elevation of privilege / Tampering] Read-only. answer_question() never
# writes, so a prompt-injected or compromised Query Agent (the only agent on
# a public endpoint) cannot alter or delete the corpus. It previously had
# s3:PutObject on the whole bucket.
resource "aws_iam_role_policy" "query_agent_store_access" {
  name = "read-only-store-bucket"
  role = aws_iam_role.query_agent_lambda_exec.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${aws_s3_bucket.store.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = aws_s3_bucket.store.arn
      }
    ]
  })
}

resource "aws_lambda_function" "query_agent" {
  function_name = "agentic-ai-query-agent"
  role          = aws_iam_role.query_agent_lambda_exec.arn
  handler       = "lambda_handler.handler"
  runtime       = "python3.12"
  # Higher than the Extraction Agent's 30s: this agent's tool calls scan a
  # whole split via S3 (parallelized, but still real network I/O) rather
  # than one DeepSeek call against local disk. Raised after a real timeout
  # on the first live invocation, not preemptively.
  timeout       = 60
  memory_size   = 512

  # [DoS] see var.lambda_reserved_concurrency.
  reserved_concurrent_executions = var.lambda_reserved_concurrency

  # [Repudiation] retained log group owned by this config (see main.tf).
  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.query_agent.name
  }

  filename         = "${path.module}/../lambda_build_query/build.zip"
  source_code_hash = filebase64sha256("${path.module}/../lambda_build_query/build.zip")

  environment {
    variables = {
      DEEPSEEK_API_KEY_PARAM = aws_ssm_parameter.deepseek_api_key.name
      STORE_S3_BUCKET        = aws_s3_bucket.store.bucket
    }
  }
}

resource "aws_cloudwatch_log_group" "query_agent" {
  name              = "/agentic-ai-maintenance-investigator/lambda/query-agent"
  retention_in_days = var.log_retention_days
}

# [Spoofing / DoS] AWS_IAM, not NONE, same reasoning as the Extraction
# Agent's URL in main.tf. The public "*" invoke permission is removed.
resource "aws_lambda_function_url" "query_agent_url" {
  function_name      = aws_lambda_function.query_agent.function_name
  authorization_type = "AWS_IAM"
}

output "query_agent_function_url" {
  value       = aws_lambda_function_url.query_agent_url.function_url
  description = "SigV4-signed POST {\"question\": \"...\", \"split\": \"silver\"} (AWS_IAM auth). The public endpoint is query_agent_api_url."
}

output "query_agent_function_name" {
  value = aws_lambda_function.query_agent.function_name
}
