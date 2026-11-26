# =============================================================================
# TEMPORARY — Test EC2 in private-a to verify the NATIVE Site-to-Site VPN path
# (AWS → Sophos → JobPac) from 10.100.10.0/24, which Davichi enabled.
#
# - No public IP, no internet route (private-a uses Davichi's VGW-only route table).
# - Shell access only via EC2 Instance Connect Endpoint (no SSH from the internet).
# - Egress is limited to the JobPac network (ICMP + 449/8471/8476); nothing else.
# - /usr/local/bin/jobpac-check.sh runs ping, TCP, and ICMP/UDP/TCP traceroute checks.
#
# Remove this file and `terraform apply` once the native path is confirmed.
# =============================================================================

data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_security_group" "sophos_test_eice" {
  name_prefix = "${var.project_name}-eice-"
  description = "EC2 Instance Connect Endpoint for the Sophos test EC2 (temp)"
  vpc_id      = var.vpc_id

  egress {
    description     = "SSH to the test instance"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.sophos_test.id]
  }

  tags = { Name = "${var.project_name}-sophos-test-eice", Purpose = "jobpac-export-temp-sophos-test" }
}

resource "aws_security_group" "sophos_test" {
  name_prefix = "${var.project_name}-sophos-test-"
  description = "Test EC2 in private-a: JobPac reachability via Sophos Site-to-Site VPN (temp)"
  vpc_id      = var.vpc_id

  tags = { Name = "${var.project_name}-sophos-test", Purpose = "jobpac-export-temp-sophos-test" }
}

resource "aws_vpc_security_group_ingress_rule" "sophos_test_ssh_from_eice" {
  security_group_id            = aws_security_group.sophos_test.id
  description                 = "SSH from the Instance Connect Endpoint"
  referenced_security_group_id = aws_security_group.sophos_test_eice.id
  from_port                   = 22
  to_port                     = 22
  ip_protocol                 = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "sophos_test_jobpac_tcp" {
  for_each = toset([for p in var.jobpac_db_ports : tostring(p)])

  security_group_id = aws_security_group.sophos_test.id
  description       = "JobPac TCP ${each.value} via Sophos VPN"
  cidr_ipv4         = var.onprem_cidr_block
  from_port         = tonumber(each.value)
  to_port           = tonumber(each.value)
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "sophos_test_jobpac_icmp" {
  security_group_id = aws_security_group.sophos_test.id
  description       = "ICMP (ping) to JobPac network via Sophos VPN"
  cidr_ipv4         = var.onprem_cidr_block
  from_port         = -1
  to_port           = -1
  ip_protocol       = "icmp"
}

# Control test: 10.220.210.0/24 is the one prefix AWS learns over BGP today.
resource "aws_vpc_security_group_egress_rule" "sophos_test_transit_icmp" {
  security_group_id = aws_security_group.sophos_test.id
  description       = "ICMP (ping) to Sophos transit network 10.220.210.0/24 (control test)"
  cidr_ipv4         = "10.220.210.0/24"
  from_port         = -1
  to_port           = -1
  ip_protocol       = "icmp"
}

resource "aws_ec2_instance_connect_endpoint" "sophos_test" {
  subnet_id          = aws_subnet.private_a.id
  security_group_ids = [aws_security_group.sophos_test_eice.id]
  preserve_client_ip = false

  tags = { Name = "${var.project_name}-sophos-test", Purpose = "jobpac-export-temp-sophos-test" }
}

resource "aws_instance" "sophos_test" {
  ami                         = data.aws_ssm_parameter.al2023_ami.value
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.private_a.id
  vpc_security_group_ids      = [aws_security_group.sophos_test.id]
  associate_public_ip_address = false

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    volume_size = 8
    volume_type = "gp3"
    encrypted   = true
  }

  # Scripts live in infra/files/. cloud-init writes them on first boot only; later
  # script edits are pushed by hand (scp) so Terraform must not replace/restart
  # the instance when they change.
  user_data = <<-EOT
    #cloud-config
    write_files:
      - path: /usr/local/bin/jobpac-check.sh
        permissions: '0755'
        encoding: b64
        content: ${base64encode(file("${path.module}/files/jobpac-check.sh"))}
      - path: /usr/local/bin/tcp-traceroute.py
        permissions: '0755'
        encoding: b64
        content: ${base64encode(file("${path.module}/files/tcp-traceroute.py"))}
  EOT

  lifecycle {
    # ami: "latest AL2023" moves over time; never replace the live test host for it
    ignore_changes = [ami, user_data]
  }

  tags = { Name = "${var.project_name}-sophos-test", Purpose = "jobpac-export-temp-sophos-test" }
}

# ---------------------------------------------------------------------------
# VPC Flow Logs on private-a — evidence of what AWS did with the test traffic
# (outbound ACCEPT to 10.128.13.219 = left the ENI; inbound ACCEPT from it =
# a reply came back). 7-day retention, 60s aggregation. Remove with this file.
# ---------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "sophos_test_flow" {
  name              = "/vpc/flow/${var.project_name}-private-a-temp"
  retention_in_days = 7
}

resource "aws_iam_role" "sophos_test_flow" {
  name = "${var.project_name}-sophos-test-flowlogs"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "vpc-flow-logs.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "sophos_test_flow" {
  name = "write-flow-logs"
  role = aws_iam_role.sophos_test_flow.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
      Resource = "${aws_cloudwatch_log_group.sophos_test_flow.arn}:*"
    }]
  })
}

resource "aws_flow_log" "sophos_test" {
  subnet_id                = aws_subnet.private_a.id
  traffic_type             = "ALL"
  log_destination_type     = "cloud-watch-logs"
  log_destination          = aws_cloudwatch_log_group.sophos_test_flow.arn
  iam_role_arn             = aws_iam_role.sophos_test_flow.arn
  max_aggregation_interval = 60

  tags = { Name = "${var.project_name}-private-a-temp", Purpose = "jobpac-export-temp-sophos-test" }
}

output "sophos_test_instance_id" {
  value = aws_instance.sophos_test.id
}

output "sophos_test_private_ip" {
  value = aws_instance.sophos_test.private_ip
}
