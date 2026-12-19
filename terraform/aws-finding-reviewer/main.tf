# TraceForce finding reviewer on AWS: a Lambda function that EventBridge Scheduler invokes hourly, as the AWS
# collector. It claims findings from TraceForce, reads their session from the lakehouse's agent_events through Athena
# and their evidence from the logs bucket, asks Claude on Amazon Bedrock through the region's geography (us, eu, jp or
# au inference profile), writes an explanation file next to the evidence and reports a verdict. Limits
# (conversations per claim, daily calls) are TraceForce settings, not inputs.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}
data "aws_partition" "current" {}

locals {
  account_id    = data.aws_caller_identity.current.account_id
  region        = data.aws_region.current.region
  partition     = data.aws_partition.current.partition
  reviewer_name = "traceforce-finding-reviewer"
  # The Bedrock inference profile that keeps the lakehouse's data in its geography (the reviewer's BedrockGeo). A
  # region in a country outside the geography (London, Zurich, Canada) has none.
  bedrock_geo = lookup({
    "us-east-1"      = "us", "us-east-2" = "us", "us-west-1" = "us", "us-west-2" = "us",
    "eu-central-1"   = "eu", "eu-west-1" = "eu", "eu-west-3" = "eu", "eu-north-1" = "eu", "eu-south-1" = "eu", "eu-south-2" = "eu",
    "ap-northeast-1" = "jp", "ap-northeast-3" = "jp",
    "ap-southeast-2" = "au", "ap-southeast-4" = "au",
  }, local.region, null)
  # The function's timeout: 30 minutes, Lambda's maximum, under the hourly schedule, so runs never overlap. The
  # function gets the same value (JOB_TIMEOUT_SECONDS): it stops claiming 10 minutes before it and finishes what it
  # claimed. Same as the GCP module, so every cloud claims for the same window.
  reviewer_timeout_seconds = 1800
  prefix_slash             = var.logs_prefix == "" ? "" : "${var.logs_prefix}/"
  bucket_arn               = "arn:${local.partition}:s3:::${var.logs_bucket}"
  # The geography's Claude inference profiles in this region (null where there is none: the plan stops).
  claude_profile_arn = local.bedrock_geo == null ? null : "arn:${local.partition}:bedrock:${local.region}:${local.account_id}:inference-profile/${local.bedrock_geo}.anthropic.claude-*"
}

# The org's API client, as one secret (client ID and secret), like the collectors. A Lambda environment can't
# reference a secret, so the reviewer reads it.
resource "aws_secretsmanager_secret" "credential" {
  name                    = "${local.reviewer_name}-credential"
  description             = "TraceForce API client for the finding reviewer"
  recovery_window_in_days = 0 # a re-apply after destroy creates it again at once
}

resource "aws_secretsmanager_secret_version" "credential" {
  secret_id = aws_secretsmanager_secret.credential.id
  secret_string = jsonencode({
    client_id     = var.traceforce_client_id
    client_secret = var.traceforce_client_secret
  })
}

resource "aws_cloudwatch_log_group" "reviewer" {
  name              = "/aws/lambda/${local.reviewer_name}"
  retention_in_days = 30
}

# The function runs as this role: lakehouse queries, objects under TraceForce's prefix, Claude on Bedrock, its
# secret and its logs. Nothing else.
resource "aws_iam_role" "reviewer" {
  name = local.reviewer_name
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.account_id } }
    }]
  })
}

# Read-only Athena on the lakehouse's workgroup, its Iceberg tables and its query results: the lakehouse module's
# own query policy.
resource "aws_iam_role_policy" "lakehouse" {
  name   = "lakehouse-query"
  role   = aws_iam_role.reviewer.id
  policy = var.query_policy_json
}

resource "aws_iam_role_policy" "reviewer" {
  name = "review"
  role = aws_iam_role.reviewer.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      # Reads the evidence objects and writes the explanation files next to them, by name.
      {
        Sid      = "EvidenceAndExplanations"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject"]
        Resource = "${local.bucket_arn}/${local.prefix_slash}*"
      },
      # Listing under the prefix lets S3 answer a missing evidence object with 404 instead of 403.
      {
        Sid       = "EvidencePrefix"
        Effect    = "Allow"
        Action    = ["s3:ListBucket"]
        Resource  = local.bucket_arn
        Condition = { StringLike = { "s3:prefix" = ["${local.prefix_slash}*"] } }
      },
      # Claude only through the geography's inference profile. The profile may route a call to any region of the
      # geography, so the models are allowed in every region, but only on a call through that profile. A direct call
      # to a model in another region is denied. The profile itself is checked without the key, so it has its own
      # statement.
      {
        Sid      = "ClaudeProfile"
        Effect   = "Allow"
        Action   = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]
        Resource = local.claude_profile_arn
      },
      {
        Sid       = "ClaudeThroughProfile"
        Effect    = "Allow"
        Action    = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]
        Resource  = "arn:${local.partition}:bedrock:*::foundation-model/anthropic.claude-*"
        Condition = { ArnLike = { "bedrock:InferenceProfileArn" = local.claude_profile_arn } }
      },
      # The first Claude call in an account subscribes it to the model in AWS Marketplace, so no one enables it by hand.
      # Only Bedrock can use these, on that call.
      {
        Sid       = "ClaudeFirstUse"
        Effect    = "Allow"
        Action    = ["aws-marketplace:Subscribe", "aws-marketplace:Unsubscribe", "aws-marketplace:ViewSubscriptions"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:CalledViaLast" = "bedrock.amazonaws.com" } }
      },
      {
        Sid      = "Credential"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = aws_secretsmanager_secret.credential.arn
      },
      {
        Sid      = "OwnLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.reviewer.arn}:*"
      },
      ], var.logs_kms_key_arn == null ? [] : [{
        Sid      = "LogsBucketKey"
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = var.logs_kms_key_arn
    }])
  })

  lifecycle {
    precondition {
      condition     = local.bedrock_geo != null
      error_message = "The finding reviewer calls Claude on Bedrock in the lakehouse's geography (US, EU, Japan or Australia). Region ${local.region} has no such endpoint."
    }
  }
}

resource "aws_lambda_function" "reviewer" {
  function_name    = local.reviewer_name
  role             = aws_iam_role.reviewer.arn
  runtime          = "provided.al2023"
  handler          = "bootstrap"
  architectures    = ["x86_64"]
  timeout          = local.reviewer_timeout_seconds
  memory_size      = 2048 # 4 conversations at a time, each up to 50,000 session rows; about 1 vCPU
  filename         = var.reviewer_zip
  source_code_hash = filebase64sha256(var.reviewer_zip)

  environment {
    variables = {
      CLOUD                            = "aws"
      LAKE                             = "athena" # the lakehouse's engine
      ATHENA_WORKGROUP                 = var.athena_workgroup
      ATHENA_TABLE                     = var.agent_events_fqn
      REVIEW_BUCKET                    = var.logs_bucket
      JOB_TIMEOUT_SECONDS              = tostring(local.reviewer_timeout_seconds)
      TRACEFORCE_API_URL               = var.traceforce_api_url
      TRACEFORCE_CREDENTIAL_SECRET_ARN = aws_secretsmanager_secret.credential.arn # {"client_id": ..., "client_secret": ...}
      # Under memory_size: Go's GC frees memory harder before the function runs out.
      GOMEMLIMIT = "1800MiB"
    }
  }

  depends_on = [
    aws_cloudwatch_log_group.reviewer,
    aws_iam_role_policy.reviewer,
    aws_iam_role_policy.lakehouse,
    aws_secretsmanager_secret_version.credential,
  ]
}

# A retry would claim a second batch and could overlap the next run; TraceForce hands out unreported findings again.
resource "aws_lambda_function_event_invoke_config" "reviewer" {
  function_name          = aws_lambda_function.reviewer.function_name
  maximum_retry_attempts = 0
}

# EventBridge Scheduler invokes the function as its own role, which may only invoke this function.
resource "aws_iam_role" "scheduler" {
  name = "${local.reviewer_name}-scheduler"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "scheduler.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.account_id } }
    }]
  })
}

resource "aws_iam_role_policy" "scheduler" {
  name = "invoke-reviewer"
  role = aws_iam_role.scheduler.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Sid = "InvokeReviewer", Effect = "Allow", Action = ["lambda:InvokeFunction"], Resource = aws_lambda_function.reviewer.arn }]
  })
}

resource "aws_scheduler_schedule" "reviewer" {
  name                         = local.reviewer_name
  schedule_expression          = "cron(0 * * * ? *)"
  schedule_expression_timezone = "Etc/UTC"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_lambda_function.reviewer.arn
    role_arn = aws_iam_role.scheduler.arn
    input    = jsonencode({})

    retry_policy {
      maximum_retry_attempts = 0 # as the function: the next run is an hour away
    }
  }

  depends_on = [aws_iam_role_policy.scheduler, aws_lambda_function_event_invoke_config.reviewer]
}
