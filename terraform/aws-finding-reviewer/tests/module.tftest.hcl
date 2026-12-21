# The finding reviewer module's grants, function and schedule, with a mocked provider (no AWS access; the run applies
# to an in-memory state).
#
#   cd terraform/aws-finding-reviewer && terraform init -backend=false && terraform test
#
# Needs Terraform >= 1.7 (mock providers); the module itself still needs only 1.5.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "111122223333" }
  }
  mock_data "aws_region" {
    defaults = { region = "us-east-2" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  # The provider validates ARN arguments even when mocked.
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::111122223333:role/traceforce-finding-reviewer-mock" }
  }
  mock_resource "aws_secretsmanager_secret" {
    defaults = { arn = "arn:aws:secretsmanager:us-east-2:111122223333:secret:traceforce-finding-reviewer-credential-mock" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:us-east-2:111122223333:log-group:/aws/lambda/traceforce-finding-reviewer" }
  }
  mock_resource "aws_lambda_function" {
    defaults = { arn = "arn:aws:lambda:us-east-2:111122223333:function:traceforce-finding-reviewer" }
  }
}

variables {
  logs_bucket              = "acme-logs"
  logs_prefix              = "traceforce"
  athena_workgroup         = "traceforce-lakehouse"
  agent_events_fqn         = "\"s3tablescatalog/acme-lakehouse\".\"traceforce\".\"agent_events\""
  query_policy_json        = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
  reviewer_zip             = "main.tf" # any file: the mocked provider uploads nothing
  traceforce_api_url       = "https://api.traceforce.co"
  traceforce_client_id     = "client-id"
  traceforce_client_secret = "client-secret"
}

# In a US region: S3 under the prefix only, Claude only through the us. profile (no direct model call), the
# Marketplace subscribe on Bedrock's first call only, its secret and logs, no KMS grant. The function runs for 30 minutes at most, hourly, and is never
# retried.
run "us_region" {
  assert {
    condition = jsondecode(aws_iam_role_policy.reviewer.policy).Statement == [
      { Sid = "EvidenceAndExplanations", Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject"], Resource = "arn:aws:s3:::acme-logs/traceforce/*" },
      { Sid = "EvidencePrefix", Effect = "Allow", Action = ["s3:ListBucket"], Resource = "arn:aws:s3:::acme-logs", Condition = { StringLike = { "s3:prefix" = ["traceforce/*"] } } },
      { Sid = "ClaudeProfile", Effect = "Allow", Action = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"], Resource = "arn:aws:bedrock:us-east-2:111122223333:inference-profile/us.anthropic.claude-*" },
      { Sid = "ClaudeThroughProfile", Effect = "Allow", Action = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"], Resource = "arn:aws:bedrock:*::foundation-model/anthropic.claude-*", Condition = { ArnLike = { "bedrock:InferenceProfileArn" = "arn:aws:bedrock:us-east-2:111122223333:inference-profile/us.anthropic.claude-*" } } },
      { Sid = "ClaudeFirstUse", Effect = "Allow", Action = ["aws-marketplace:Subscribe", "aws-marketplace:Unsubscribe", "aws-marketplace:ViewSubscriptions"], Resource = "*", Condition = { StringEquals = { "aws:CalledViaLast" = "bedrock.amazonaws.com" } } },
      { Sid = "Credential", Effect = "Allow", Action = ["secretsmanager:GetSecretValue"], Resource = aws_secretsmanager_secret.credential.arn },
      { Sid = "OwnLogs", Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "arn:aws:logs:us-east-2:111122223333:log-group:/aws/lambda/traceforce-finding-reviewer:*" },
    ]
    error_message = "The function's role must get the evidence objects under the prefix, Claude only through the us. profile, the Marketplace subscribe through Bedrock only, its secret and its logs, and nothing else."
  }
  assert {
    condition     = aws_iam_role_policy.lakehouse.policy == var.query_policy_json
    error_message = "The function's role must carry the lakehouse's query policy as given."
  }
  assert {
    condition = aws_lambda_function.reviewer.environment[0].variables == tomap({
      CLOUD                            = "aws"
      LAKE                             = "athena"
      ATHENA_WORKGROUP                 = "traceforce-lakehouse"
      ATHENA_TABLE                     = "\"s3tablescatalog/acme-lakehouse\".\"traceforce\".\"agent_events\""
      REVIEW_BUCKET                    = "acme-logs"
      JOB_TIMEOUT_SECONDS              = "1800"
      TRACEFORCE_API_URL               = "https://api.traceforce.co"
      TRACEFORCE_CREDENTIAL_SECRET_ARN = aws_secretsmanager_secret.credential.arn
      GOMEMLIMIT                       = "1800MiB"
    })
    error_message = "The function must get CLOUD=aws, LAKE=athena, the workgroup, the agent_events table, the bucket, its timeout, the API URL, the secret's ARN and GOMEMLIMIT under its memory, and no credential."
  }
  assert {
    condition     = aws_lambda_function.reviewer.timeout == 1800 && aws_lambda_function.reviewer.runtime == "provided.al2023" && aws_lambda_function.reviewer.handler == "bootstrap" && aws_lambda_function.reviewer.architectures == tolist(["x86_64"])
    error_message = "The function must be the x86_64 bootstrap on provided.al2023, with the timeout it gets as JOB_TIMEOUT_SECONDS."
  }
  assert {
    condition     = jsondecode(aws_secretsmanager_secret_version.credential.secret_string) == { client_id = "client-id", client_secret = "client-secret" }
    error_message = "The secret must hold the API client as {client_id, client_secret}."
  }
  assert {
    condition     = aws_scheduler_schedule.reviewer.schedule_expression == "cron(0 * * * ? *)" && aws_scheduler_schedule.reviewer.target[0].arn == aws_lambda_function.reviewer.arn
    error_message = "The schedule must invoke the function hourly."
  }
  assert {
    condition     = aws_scheduler_schedule.reviewer.target[0].retry_policy[0].maximum_retry_attempts == 0 && aws_lambda_function_event_invoke_config.reviewer.maximum_retry_attempts == 0
    error_message = "Neither the schedule nor Lambda may retry a run."
  }
  assert {
    condition     = jsondecode(aws_iam_role_policy.scheduler.policy).Statement == [{ Sid = "InvokeReviewer", Effect = "Allow", Action = ["lambda:InvokeFunction"], Resource = aws_lambda_function.reviewer.arn }]
    error_message = "The schedule's role may only invoke the function."
  }
}

# In an EU region with a KMS key: the eu. profile and the KMS grant.
run "eu_region_kms" {
  variables {
    logs_kms_key_arn = "arn:aws:kms:eu-west-1:111122223333:key/00000000-0000-0000-0000-000000000000"
  }
  override_data {
    target = data.aws_region.current
    values = { region = "eu-west-1" }
  }
  assert {
    condition = [for s in jsondecode(aws_iam_role_policy.reviewer.policy).Statement : [s.Resource, try(s.Condition.ArnLike["bedrock:InferenceProfileArn"], null)] if startswith(s.Sid, "Claude") && s.Sid != "ClaudeFirstUse"] == [
      ["arn:aws:bedrock:eu-west-1:111122223333:inference-profile/eu.anthropic.claude-*", null],
      ["arn:aws:bedrock:*::foundation-model/anthropic.claude-*", "arn:aws:bedrock:eu-west-1:111122223333:inference-profile/eu.anthropic.claude-*"],
    ]
    error_message = "In an EU region the function must call Claude only through the eu. profile."
  }
  assert {
    condition     = [for s in jsondecode(aws_iam_role_policy.reviewer.policy).Statement : s if s.Sid == "LogsBucketKey"] == [{ Sid = "LogsBucketKey", Effect = "Allow", Action = ["kms:Decrypt", "kms:GenerateDataKey"], Resource = var.logs_kms_key_arn }]
    error_message = "With a KMS key the function must decrypt the evidence and encrypt its explanation files with it."
  }
}

# An empty prefix: the whole bucket.
run "empty_prefix" {
  variables {
    logs_prefix = ""
  }
  assert {
    condition     = jsondecode(aws_iam_role_policy.reviewer.policy).Statement[0].Resource == "arn:aws:s3:::acme-logs/*"
    error_message = "With an empty prefix the function must use the objects in the whole bucket."
  }
}

# London has no Claude endpoint in its geography: the plan fails.
run "region_without_geography" {
  command = plan
  override_data {
    target = data.aws_region.current
    values = { region = "eu-west-2" }
  }
  expect_failures = [aws_iam_role_policy.reviewer]
}

# agent_events_fqn must be the lakehouse module's quoted "catalog"."namespace"."table".
run "unquoted_table" {
  command = plan
  variables {
    agent_events_fqn = "traceforce.agent_events"
  }
  expect_failures = [var.agent_events_fqn]
}

run "empty_credential" {
  command = plan
  variables {
    traceforce_client_secret = " "
  }
  expect_failures = [var.traceforce_client_secret]
}
