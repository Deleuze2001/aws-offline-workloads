output "artifact_bucket_name" {
  description = "S3 bucket used for staged models and repositories."
  value       = aws_s3_bucket.artifacts.id
}

output "github_actions_role_arn" {
  description = "Set this as the AWS_ROLE_ARN GitHub Actions repository variable."
  value       = aws_iam_role.github_actions.arn
}

output "project_name" {
  description = "Set this as the PROJECT_NAME GitHub Actions repository variable."
  value       = var.project_name
}

output "aws_region" {
  description = "Set this as the AWS_REGION GitHub Actions repository variable."
  value       = var.aws_region
}

output "stager_instance_id" {
  value = aws_instance.stager.id
}

output "stager_public_ip" {
  value = aws_instance.stager.public_ip
}

output "offline_instance_id" {
  value = aws_instance.offline.id
}

output "offline_private_ip" {
  value = aws_instance.offline.private_ip
}

output "github_runner_security_group_id" {
  value = aws_security_group.github_runner_access.id
}

output "ollama_tunnel_command" {
  description = "Example command for reaching the offline Ollama API through the stager."
  value       = "ssh -L 11434:${aws_instance.offline.private_ip}:11434 ec2-user@${aws_instance.stager.public_ip}"
}
