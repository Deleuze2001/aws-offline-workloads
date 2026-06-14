locals {
  common_tags = {
    Project   = var.project_name
    ManagedBy = "terraform"
  }

  artifact_bucket_name = "${var.project_name}-${data.aws_caller_identity.current.account_id}-${var.aws_region}-artifacts"
  github_subject       = "repo:${var.github_repository}:ref:refs/heads/${var.github_default_branch}"
  offline_private_ip   = cidrhost(var.isolated_subnet_cidr, 10)
}
