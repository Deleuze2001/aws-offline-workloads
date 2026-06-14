resource "aws_key_pair" "operator" {
  key_name   = "${var.project_name}-operator"
  public_key = var.ssh_public_key
}

resource "aws_instance" "stager" {
  ami                         = data.aws_ssm_parameter.al2023_ami.value
  instance_type               = var.stager_instance_type
  subnet_id                   = aws_subnet.public.id
  associate_public_ip_address = true
  key_name                    = aws_key_pair.operator.key_name
  iam_instance_profile        = aws_iam_instance_profile.stager.name
  monitoring                  = var.enable_detailed_monitoring

  vpc_security_group_ids = [
    aws_security_group.stager.id,
    aws_security_group.github_runner_access.id,
  ]

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "disabled"
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.stager_root_volume_gib
    encrypted             = true
    delete_on_termination = true
  }

  user_data = templatefile("${path.module}/templates/stager-user-data.sh.tftpl", {
    offline_private_ip = local.offline_private_ip
  })

  user_data_replace_on_change = true

  tags = {
    Name = "${var.project_name}-stager"
    Role = "stager"
  }

  depends_on = [aws_route_table_association.public]
}

resource "aws_instance" "offline" {
  ami                         = data.aws_ssm_parameter.al2023_ami.value
  instance_type               = var.offline_instance_type
  subnet_id                   = aws_subnet.isolated.id
  private_ip                  = local.offline_private_ip
  associate_public_ip_address = false
  key_name                    = aws_key_pair.operator.key_name
  iam_instance_profile        = aws_iam_instance_profile.offline.name
  monitoring                  = var.enable_detailed_monitoring

  vpc_security_group_ids = [aws_security_group.offline.id]

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "disabled"
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.offline_root_volume_gib
    encrypted             = true
    delete_on_termination = true
  }

  user_data = templatefile("${path.module}/templates/offline-user-data.sh.tftpl", {
    aws_region = var.aws_region
  })

  user_data_replace_on_change = true

  tags = {
    Name = "${var.project_name}-offline"
    Role = "offline"
  }

  depends_on = [
    aws_route_table_association.isolated,
    aws_vpc_endpoint.s3,
  ]
}
