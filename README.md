# AWS Offline Workloads

Terraform and GitHub Actions for staging Git repositories and Ollama models onto an EC2 instance that cannot initiate internet connections. The isolated instance can reach only the project S3 bucket through an S3 gateway VPC endpoint.

## Architecture

```mermaid
flowchart LR
  GH[GitHub Actions runner] -->|OIDC: EC2 control| AWS[AWS APIs]
  GH -->|temporary runner /32 + SSH| STAGER[Public staging EC2]
  STAGER -->|HTTPS downloads| INTERNET[GitHub and Ollama]
  STAGER -->|upload artifacts| S3[(Private S3 bucket)]
  GH -->|SSH ProxyJump| OFFLINE[Isolated EC2]
  OFFLINE -->|HTTPS through gateway endpoint| S3
  STAGER -->|private TCP 11434| OFFLINE
```

The offline subnet has no NAT gateway and no default route. Its instance has no public IP. Its security group permits outbound VPC DNS and TCP 443 to the regional AWS-managed S3 prefix list; IAM further limits reads to this bucket through this VPC endpoint. It cannot initiate connections to the staging host or the internet.

The staging instance is intentionally internet-capable. It downloads Ollama and model weights, uploads them to S3, and acts as the SSH jump host. GitHub-hosted runners receive temporary SSH access through a per-run `/32` security-group rule that is revoked on success or failure.

## What Gets Created

- One VPC with public and isolated subnets
- One internet-connected staging EC2 instance
- One isolated EC2 instance for repositories and Ollama
- One private, encrypted, versioned S3 artifact bucket
- One free S3 gateway VPC endpoint with a bucket-only endpoint policy
- EC2 instance roles with staged-artifact permissions
- A GitHub Actions OIDC role for instance control and temporary SSH ingress
- Three manually dispatched workflows:
  - `Instance control`: status, start, stop, or restart both EC2 instances
  - `Stage Ollama model`: pull an Ollama model and install it offline
  - `Stage repository`: package a repository owned by the same GitHub account and install it offline

## Quickstart

### 1. Prerequisites

Install and authenticate:

- Terraform `>= 1.8`
- AWS CLI v2 with permission to create VPC, EC2, S3, and IAM resources
- OpenSSH client
- GitHub CLI, recommended for configuring repository variables and secrets

Your GitHub repository's default branch must match `github_default_branch`, which defaults to `main`. GitHub Actions must be enabled for the repository.

### 2. Generate the SSH key

Use a dedicated key with no passphrase because GitHub Actions must load it non-interactively:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/aws-offline-workloads -C aws-offline-workloads -N ''
```

The public key goes to Terraform. The private key becomes a GitHub Actions secret and is never copied to either EC2 instance.

### 3. Configure Terraform

```bash
cd infra/terraform
cp terraform.tfvars.example terraform.tfvars
```

Edit `terraform.tfvars` and set at least:

```hcl
aws_region        = "us-east-1"
github_repository = "YOUR_GITHUB_USER/aws-offline-workloads"
ssh_public_key    = "ssh-ed25519 AAAA..."
```

Set `ssh_allowed_cidrs` to your own public `/32` if you want direct operator SSH. It can remain empty when only GitHub Actions will connect.

If the AWS account already has the GitHub OIDC provider, add its ARN to avoid trying to create a duplicate:

```hcl
github_oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
```

The default offline instance is CPU-only. Ollama works on CPU, but large models will be slow. GPU instances require a GPU-ready AMI and driver strategy, which this baseline deliberately does not pretend to configure.

### 4. Deploy

```bash
terraform init
terraform fmt -check
terraform validate
terraform plan -out offline.tfplan
terraform apply offline.tfplan
```

This project uses local Terraform state by default. Store that state securely, or configure a separate pre-existing remote backend before deployment. Do not use the artifact bucket as the initial backend because Terraform creates that bucket.

### 5. Configure GitHub

Set these repository **variables** from Terraform outputs:

| Variable | Terraform output |
|---|---|
| `AWS_REGION` | `aws_region` |
| `AWS_ROLE_ARN` | `github_actions_role_arn` |
| `AWS_ARTIFACT_BUCKET` | `artifact_bucket_name` |
| `PROJECT_NAME` | `project_name` |

With GitHub CLI, from the repository root:

```bash
cd infra/terraform
gh variable set AWS_REGION --body "$(terraform output -raw aws_region)"
gh variable set AWS_ROLE_ARN --body "$(terraform output -raw github_actions_role_arn)"
gh variable set AWS_ARTIFACT_BUCKET --body "$(terraform output -raw artifact_bucket_name)"
gh variable set PROJECT_NAME --body "$(terraform output -raw project_name)"
gh secret set OFFLINE_SSH_PRIVATE_KEY < ~/.ssh/aws-offline-workloads
```

Required and optional repository **secrets**:

| Secret | Required | Purpose |
|---|---|---|
| `OFFLINE_SSH_PRIVATE_KEY` | Yes | Dedicated private key matching `ssh_public_key` |
| `STAGING_GITHUB_TOKEN` | Only for private source repositories | Fine-grained PAT with read-only `Contents` access to the repositories that may be staged |

Do not grant `STAGING_GITHUB_TOKEN` write or administration permissions. Public repositories normally need no extra token. The workflow's standard `GITHUB_TOKEN` cannot read a different private repository.

GitHub Actions uses OIDC, so no AWS access key or secret access key is stored in GitHub. The Terraform trust policy permits only the configured repository and default branch.

### 6. Run the workflows

Open the repository's **Actions** tab and use **Run workflow**:

1. Run `Instance control` with `status` to verify discovery.
2. Run `Stage Ollama model` with a model such as `llama3.2:3b`.
3. Run `Stage repository` with a repository name such as `my-api`; optionally provide a branch, tag, or commit.

Ollama cloud model names ending in `:cloud` are rejected because they have no local weights to stage. Model staging can require substantial time and disk space. Increase both root-volume variables before applying Terraform if you plan to stage large models.

Repositories are installed at:

```text
/srv/repos/REPOSITORY/releases/COMMIT
/srv/repos/REPOSITORY/current -> releases/COMMIT
```

Ollama listens on the offline host's private address at TCP `11434`. Cloud features are disabled with `OLLAMA_NO_CLOUD=1`. By default, only the staging security group can reach the API.

## Operator Access

Get the generated SSH tunnel command:

```bash
cd infra/terraform
terraform output -raw ollama_tunnel_command
```

Run it with your private key if needed:

```bash
ssh -i ~/.ssh/aws-offline-workloads \
  -L 11434:OFFLINE_PRIVATE_IP:11434 \
  ec2-user@STAGER_PUBLIC_IP
```

Then call Ollama locally:

```bash
curl http://127.0.0.1:11434/api/tags
```

To SSH to the isolated host through the staging host:

```bash
ssh -i ~/.ssh/aws-offline-workloads \
  -J ec2-user@STAGER_PUBLIC_IP \
  ec2-user@OFFLINE_PRIVATE_IP
```

Your current public IP must be present in `ssh_allowed_cidrs` for these manual commands.

## Workflow Behavior

`Instance control` affects the two EC2 instances. S3, IAM, and VPC resources remain available because they do not have start/stop states. `restart` starts stopped instances and reboots running instances.

`Stage Ollama model` starts both instances when necessary, installs the current official Linux Ollama distribution on the staging host, pulls the requested model, writes runtime and model files to S3, imports them on the isolated host, and verifies the private API.

`Stage repository` checks out `GITHUB_OWNER/INPUT_NAME` on the runner, excludes `.git`, uploads the archive through the staging host, and atomically updates the `current` symlink on the isolated host. GitHub credentials never enter the archive or either EC2 instance.

## Security Notes

- S3 is the isolated host's only routed external destination. VPC DNS and EC2 instance metadata are local infrastructure services, not internet routes.
- Security groups are stateful, so the offline host can answer inbound SSH and Ollama connections without a broad outbound rule.
- The artifact bucket blocks all public access, enforces TLS, versioning, and server-side encryption.
- The offline EC2 role is read-only and requires `aws:SourceVpce` to match this project's S3 endpoint.
- IMDSv2 is required on both instances.
- Host keys use SSH `accept-new` on ephemeral GitHub runners. For stricter trust, bake known host keys into an AMI or maintain them as protected repository data.
- Staged artifacts are trusted administrative input. Limit workflow dispatch access and protect the default branch with reviews.
- The workflow role can control only EC2 instances tagged with this project and can edit only the dedicated runner-access security group.

## Costs

The primary costs are the two EC2 instances, their gp3 volumes, S3 storage, and public IPv4 time. The S3 gateway endpoint has no hourly charge. Stop EC2 instances when idle, but EBS and S3 continue to incur storage costs. Ollama models can consume tens or hundreds of GiB.

## Teardown

The bucket uses `force_destroy = false` to prevent accidental model deletion. Empty all object versions before destroying the stack, then run:

```bash
cd infra/terraform
terraform destroy
```

## References

- [AWS S3 gateway endpoints](https://docs.aws.amazon.com/vpc/latest/privatelink/vpc-endpoints-s3.html)
- [AWS-managed prefix lists](https://docs.aws.amazon.com/vpc/latest/userguide/working-with-aws-managed-prefix-lists.html)
- [GitHub Actions OIDC with AWS](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws)
- [Amazon Linux 2023 AWS CLI v2](https://docs.aws.amazon.com/linux/al2023/ug/awscli2.html)
- [Ollama Linux installation](https://docs.ollama.com/linux)
- [Ollama server configuration and local-only mode](https://docs.ollama.com/faq)
