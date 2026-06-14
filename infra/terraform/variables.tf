variable "aws_region" {
  description = "AWS region in which to deploy all resources."
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Lowercase project identifier used in names and discovery tags."
  type        = string
  default     = "aws-offline-workloads"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{2,30}[a-z0-9]$", var.project_name))
    error_message = "project_name must be 4-32 lowercase letters, numbers, or hyphens and cannot start or end with a hyphen."
  }
}

variable "github_repository" {
  description = "GitHub repository allowed to assume the Actions role, in owner/repository form."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "github_repository must use owner/repository form."
  }
}

variable "github_default_branch" {
  description = "Branch allowed to assume the GitHub Actions role."
  type        = string
  default     = "main"
}

variable "github_oidc_provider_arn" {
  description = "Existing GitHub Actions OIDC provider ARN. Leave null to create it."
  type        = string
  default     = null
  nullable    = true
}

variable "ssh_public_key" {
  description = "OpenSSH public key installed on both EC2 instances."
  type        = string
  sensitive   = true
}

variable "ssh_allowed_cidrs" {
  description = "Optional persistent CIDRs allowed to SSH to the staging host. GitHub Actions adds a temporary runner /32 separately."
  type        = list(string)
  default     = []
}

variable "ollama_client_cidrs" {
  description = "Optional VPC or connected-network CIDRs allowed to call the offline Ollama API. The staging host is always allowed."
  type        = list(string)
  default     = []
}

variable "vpc_cidr" {
  description = "VPC IPv4 CIDR."
  type        = string
  default     = "10.42.0.0/16"
}

variable "public_subnet_cidr" {
  description = "Public staging subnet IPv4 CIDR."
  type        = string
  default     = "10.42.1.0/24"
}

variable "isolated_subnet_cidr" {
  description = "Isolated workload subnet IPv4 CIDR."
  type        = string
  default     = "10.42.10.0/24"
}

variable "stager_instance_type" {
  description = "EC2 instance type used to download and stage artifacts."
  type        = string
  default     = "t3.small"
}

variable "offline_instance_type" {
  description = "EC2 instance type used to run offline workloads. The default is CPU-only."
  type        = string
  default     = "m7i.xlarge"
}

variable "cpu_architecture" {
  description = "AMI and Ollama CPU architecture."
  type        = string
  default     = "x86_64"

  validation {
    condition     = contains(["x86_64", "arm64"], var.cpu_architecture)
    error_message = "cpu_architecture must be x86_64 or arm64."
  }
}

variable "stager_root_volume_gib" {
  description = "Staging host root volume size. Increase this for very large Ollama models."
  type        = number
  default     = 200
}

variable "offline_root_volume_gib" {
  description = "Offline host root volume size."
  type        = number
  default     = 300
}

variable "artifact_retention_days" {
  description = "Days before staged S3 objects expire. Zero disables expiration."
  type        = number
  default     = 0

  validation {
    condition     = var.artifact_retention_days >= 0
    error_message = "artifact_retention_days cannot be negative."
  }
}

variable "enable_detailed_monitoring" {
  description = "Enable one-minute EC2 monitoring."
  type        = bool
  default     = false
}
