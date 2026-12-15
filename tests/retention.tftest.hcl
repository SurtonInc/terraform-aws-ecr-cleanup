mock_provider "aws" {
  mock_data "aws_partition" { defaults = { partition = "aws" } }
  mock_data "aws_region" { defaults = { name = "us-west-2" } }
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_resource "aws_iam_role" { defaults = { arn = "arn:aws:iam::123456789012:role/cleanup" } }
  mock_resource "aws_iam_policy" { defaults = { arn = "arn:aws:iam::123456789012:policy/cleanup" } }
  mock_resource "aws_lambda_function" { defaults = { arn = "arn:aws:lambda:us-west-2:123456789012:function:cleanup" } }
  mock_resource "aws_cloudwatch_event_rule" { defaults = { arn = "arn:aws:events:us-west-2:123456789012:rule/cleanup" } }
  mock_resource "aws_cloudwatch_log_group" { defaults = { arn = "arn:aws:logs:us-west-2:123456789012:log-group:/aws/lambda/test-cleanup" } }
}
variables {
  name_prefix      = "test-us-west-2"
  repository_names = ["example-api"]
  protected_images = ["123456789012.dkr.ecr.us-west-2.amazonaws.com/example-api@sha256:fixture"]
}
run "stable_lambda_package" {
  command = plan
  assert {
    condition = (
      data.archive_file.lambda_zip.output_file_mode == "0660" &&
      aws_lambda_function.ecr_cleanup.source_code_hash == data.archive_file.lambda_zip.output_base64sha256
    )
    error_message = "Use a fixed ZIP mode and track changes to the packaged Lambda code."
  }
}

run "dry_run_has_no_delete_permission" {
  command = apply
  assert {
    condition     = aws_lambda_function.ecr_cleanup.environment[0].variables["PROTECTED_IMAGES_GZIP"] == base64gzip(jsonencode(var.protected_images))
    error_message = "Explicit pins must be passed losslessly in compressed form."
  }
  assert {
    condition     = !strcontains(aws_iam_policy.lambda_policy.policy, "ecr:BatchDeleteImage") && aws_lambda_function.ecr_cleanup.environment[0].variables["DRY_RUN"] == "true"
    error_message = "Dry-run must prevent deletion both in code configuration and IAM."
  }
  assert {
    condition     = strcontains(aws_iam_policy.lambda_policy.policy, "apprunner:ListServices") && strcontains(aws_iam_policy.lambda_policy.policy, "apprunner:DescribeService")
    error_message = "App Runner discovery must work with the deployed role, including accounts with no services."
  }
  assert {
    condition = alltrue([
      for action in ["batch:DescribeJobQueues", "batch:ListJobs", "batch:DescribeJobs"] :
      strcontains(aws_iam_policy.lambda_policy.policy, action)
    ])
    error_message = "Queued Batch job discovery requires all of its read permissions."
  }
  assert {
    condition     = aws_lambda_function.ecr_cleanup.runtime == "python3.14" && aws_lambda_function.ecr_cleanup.reserved_concurrent_executions == 1 && aws_lambda_function.ecr_cleanup.memory_size == 1024
    error_message = "Use a supported runtime and avoid concurrent cleaners."
  }
}
run "enabled_deletion_is_scoped_to_requested_repositories" {
  command = apply
  variables { dry_run = false }
  assert {
    condition = alltrue([
      for statement in jsondecode(aws_iam_policy.lambda_policy.policy).Statement :
      !contains(statement.Action, "ecr:BatchDeleteImage") || statement.Resource == ["arn:aws:ecr:us-west-2:123456789012:repository/example-api"]
    ])
    error_message = "Deletion permission must not escape the configured repository set."
  }
  assert {
    condition     = strcontains(aws_iam_policy.lambda_policy.policy, "ecs:DescribeServiceRevisions") && strcontains(aws_iam_policy.lambda_policy.policy, "ecr:BatchGetImage")
    error_message = "Rollback digest and manifest discovery need their read permissions."
  }
}
run "invalid_retention_fails" {
  command = plan
  variables { retention_days = 0 }
  expect_failures = [var.retention_days]
}
run "invalid_repository_list_fails" {
  command = plan
  variables { repository_names = [] }
  expect_failures = [var.repository_names]
}
run "schedule_can_be_disabled" {
  command = apply
  variables { schedule_enabled = false }
  assert {
    condition     = aws_cloudwatch_event_rule.schedule.state == "DISABLED"
    error_message = "The schedule disable switch must be honored."
  }
}
run "retired_recipes_are_revision_qualified_and_compressed" {
  command = apply
  variables {
    retired_task_definition_arns = ["arn:aws:ecs:us-west-2:123456789012:task-definition/retired:3"]
  }
  assert {
    condition     = aws_lambda_function.ecr_cleanup.environment[0].variables["RETIRED_TASK_DEFINITIONS_GZIP"] == base64gzip(jsonencode(sort(tolist(var.retired_task_definition_arns))))
    error_message = "The Lambda must receive the exact explicit retirement list."
  }
}
run "unqualified_retired_recipe_is_rejected" {
  command = plan
  variables { retired_task_definition_arns = ["retired"] }
  expect_failures = [var.retired_task_definition_arns]
}
