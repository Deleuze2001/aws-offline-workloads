resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${var.project_name}-vpc"
  }
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id

  tags = {
    Name = "${var.project_name}-igw"
  }
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.this.id
  cidr_block              = var.public_subnet_cidr
  map_public_ip_on_launch = true

  tags = {
    Name = "${var.project_name}-public"
    Tier = "public"
  }
}

resource "aws_subnet" "isolated" {
  vpc_id                  = aws_vpc.this.id
  cidr_block              = var.isolated_subnet_cidr
  map_public_ip_on_launch = false

  tags = {
    Name = "${var.project_name}-isolated"
    Tier = "isolated"
  }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }

  tags = {
    Name = "${var.project_name}-public"
  }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

# Deliberately has no default route, NAT gateway, or internet gateway route.
resource "aws_route_table" "isolated" {
  vpc_id = aws_vpc.this.id

  tags = {
    Name = "${var.project_name}-isolated"
  }
}

resource "aws_route_table_association" "isolated" {
  subnet_id      = aws_subnet.isolated.id
  route_table_id = aws_route_table.isolated.id
}

data "aws_iam_policy_document" "s3_endpoint" {
  statement {
    sid    = "ProjectBucketOnly"
    effect = "Allow"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = [
      "s3:GetObject",
      "s3:ListBucket",
      "s3:PutObject",
    ]

    resources = [
      aws_s3_bucket.artifacts.arn,
      "${aws_s3_bucket.artifacts.arn}/*",
    ]
  }
}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.public.id, aws_route_table.isolated.id]
  policy            = data.aws_iam_policy_document.s3_endpoint.json

  tags = {
    Name = "${var.project_name}-s3"
  }
}

resource "aws_security_group" "stager" {
  name                   = "${var.project_name}-stager"
  description            = "Internet-capable artifact staging host"
  vpc_id                 = aws_vpc.this.id
  revoke_rules_on_delete = true

  ingress = []
  egress = [{
    cidr_blocks      = ["0.0.0.0/0"]
    description      = "Stager internet access"
    from_port        = 0
    ipv6_cidr_blocks = []
    prefix_list_ids  = []
    protocol         = "-1"
    security_groups  = []
    self             = false
    to_port          = 0
  }]

  tags = {
    Name = "${var.project_name}-stager"
    Role = "stager"
  }
}

resource "aws_vpc_security_group_ingress_rule" "stager_static_ssh" {
  for_each = toset(var.ssh_allowed_cidrs)

  security_group_id = aws_security_group.stager.id
  description       = "Persistent operator SSH access"
  cidr_ipv4         = each.value
  from_port         = 22
  to_port           = 22
  ip_protocol       = "tcp"
}

# GitHub Actions creates and revokes a temporary /32 ingress rule on this group.
resource "aws_security_group" "github_runner_access" {
  name                   = "${var.project_name}-github-runner-access"
  description            = "Ephemeral SSH ingress managed by GitHub Actions"
  vpc_id                 = aws_vpc.this.id
  revoke_rules_on_delete = true

  ingress = []
  egress  = []

  tags = {
    Name = "${var.project_name}-github-runner-access"
    Role = "github-runner-access"
  }
}

resource "aws_security_group" "offline" {
  name                   = "${var.project_name}-offline"
  description            = "Isolated workload host with S3-only routed egress"
  vpc_id                 = aws_vpc.this.id
  revoke_rules_on_delete = true

  ingress = []
  egress  = []

  tags = {
    Name = "${var.project_name}-offline"
    Role = "offline"
  }
}

resource "aws_vpc_security_group_ingress_rule" "offline_ssh_from_stager" {
  security_group_id            = aws_security_group.offline.id
  description                  = "SSH through staging host"
  referenced_security_group_id = aws_security_group.stager.id
  from_port                    = 22
  to_port                      = 22
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "offline_ollama_from_stager" {
  security_group_id            = aws_security_group.offline.id
  description                  = "Ollama API from staging host"
  referenced_security_group_id = aws_security_group.stager.id
  from_port                    = 11434
  to_port                      = 11434
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "offline_ollama_clients" {
  for_each = toset(var.ollama_client_cidrs)

  security_group_id = aws_security_group.offline.id
  description       = "Ollama API from approved internal clients"
  cidr_ipv4         = each.value
  from_port         = 11434
  to_port           = 11434
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "offline_s3_https" {
  security_group_id = aws_security_group.offline.id
  description       = "HTTPS to the regional S3 prefix list only"
  prefix_list_id    = aws_vpc_endpoint.s3.prefix_list_id
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "offline_dns_udp" {
  security_group_id = aws_security_group.offline.id
  description       = "DNS to the VPC resolver"
  cidr_ipv4         = "${cidrhost(var.vpc_cidr, 2)}/32"
  from_port         = 53
  to_port           = 53
  ip_protocol       = "udp"
}

resource "aws_vpc_security_group_egress_rule" "offline_dns_tcp" {
  security_group_id = aws_security_group.offline.id
  description       = "TCP DNS fallback to the VPC resolver"
  cidr_ipv4         = "${cidrhost(var.vpc_cidr, 2)}/32"
  from_port         = 53
  to_port           = 53
  ip_protocol       = "tcp"
}
