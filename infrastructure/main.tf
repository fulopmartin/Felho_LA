terraform {
  required_version = ">= 1.5, < 2.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }
}

provider "aws" {
  region = "eu-central-1"

  default_tags {
    tags = {
      Project   = var.project_name
      ManagedBy = "Terraform"
    }
  }
}

variable "project_name" {
  type    = string
  default = "hallgatoi-archivum"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,18}[a-z0-9]$", var.project_name))
    error_message = "A projektnév 3–20 karakterből állhat, és csak kisbetűt, számot és kötőjelet tartalmazhat."
  }
}

variable "allowed_client_cidrs" {
  type    = set(string)
  default = ["0.0.0.0/0"]

  validation {
    condition     = length(var.allowed_client_cidrs) > 0 && alltrue([for cidr in var.allowed_client_cidrs : can(cidrnetmask(cidr))])
    error_message = "Legalább egy érvényes IPv4 CIDR szükséges."
  }
}

variable "allow_data_destroy" {
  type    = bool
  default = false
}

locals {
  subnets = {
    a = { az = "eu-central-1a", public = "10.0.0.0/24", private = "10.0.10.0/24" }
    b = { az = "eu-central-1b", public = "10.0.1.0/24", private = "10.0.11.0/24" }
  }
  app_zip      = "${path.module}/.build/application.zip"
  lambda_zip   = "${path.module}/.build/lambda.zip"
  app_sha256   = filesha256(local.app_zip)
  runtime_name = "${var.project_name}-pdf-worker"
}

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_vpc" "archive" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true
}

resource "aws_subnet" "public" {
  for_each          = local.subnets
  vpc_id            = aws_vpc.archive.id
  availability_zone = each.value.az
  cidr_block        = each.value.public

  tags = { Name = "${var.project_name}-public-${each.key}" }
}

resource "aws_subnet" "private" {
  for_each          = local.subnets
  vpc_id            = aws_vpc.archive.id
  availability_zone = each.value.az
  cidr_block        = each.value.private

  tags = { Name = "${var.project_name}-private-${each.key}" }
}

resource "aws_internet_gateway" "archive" {
  vpc_id = aws_vpc.archive.id
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.archive.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.archive.id
  }
}

resource "aws_route_table_association" "public" {
  for_each       = aws_subnet.public
  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

resource "aws_eip" "nat" {
  for_each = local.subnets
  domain   = "vpc"
}

resource "aws_nat_gateway" "archive" {
  for_each      = local.subnets
  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id
  depends_on    = [aws_internet_gateway.archive, aws_route_table_association.public]
}

resource "aws_route_table" "private" {
  for_each = local.subnets
  vpc_id   = aws_vpc.archive.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.archive[each.key].id
  }
}

resource "aws_route_table_association" "private" {
  for_each       = aws_subnet.private
  subnet_id      = each.value.id
  route_table_id = aws_route_table.private[each.key].id
}

resource "aws_security_group" "alb" {
  name_prefix = "${var.project_name}-alb-"
  description = "Public Application Load Balancer"
  vpc_id      = aws_vpc.archive.id
}

resource "aws_security_group" "ec2" {
  name_prefix = "${var.project_name}-ec2-"
  description = "Docker hosts in the private subnets"
  vpc_id      = aws_vpc.archive.id
}

resource "aws_security_group" "lambda" {
  name_prefix = "${var.project_name}-lambda-"
  description = "PDF indexer"
  vpc_id      = aws_vpc.archive.id
}

resource "aws_security_group" "rds" {
  name_prefix = "${var.project_name}-rds-"
  description = "Private PostgreSQL"
  vpc_id      = aws_vpc.archive.id
}

resource "aws_security_group" "secrets_endpoint" {
  name_prefix = "${var.project_name}-secrets-"
  description = "Secrets Manager VPC endpoint"
  vpc_id      = aws_vpc.archive.id
}

resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  for_each          = var.allowed_client_cidrs
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = each.value
  from_port         = 80
  to_port           = 80
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "alb_to_app" {
  for_each                     = toset(["8000", "8501"])
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.ec2.id
  from_port                    = tonumber(each.key)
  to_port                      = tonumber(each.key)
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "app_from_alb" {
  for_each                     = toset(["8000", "8501"])
  security_group_id            = aws_security_group.ec2.id
  referenced_security_group_id = aws_security_group.alb.id
  from_port                    = tonumber(each.key)
  to_port                      = tonumber(each.key)
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "ec2_https" {
  security_group_id = aws_security_group.ec2.id
  cidr_ipv4         = "0.0.0.0/0"
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "to_postgres" {
  for_each = {
    ec2    = aws_security_group.ec2.id
    lambda = aws_security_group.lambda.id
  }

  security_group_id            = each.value
  referenced_security_group_id = aws_security_group.rds.id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "postgres" {
  for_each = {
    ec2    = aws_security_group.ec2.id
    lambda = aws_security_group.lambda.id
  }

  security_group_id            = aws_security_group.rds.id
  referenced_security_group_id = each.value
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "secrets" {
  for_each = {
    ec2    = aws_security_group.ec2.id
    lambda = aws_security_group.lambda.id
  }

  security_group_id            = aws_security_group.secrets_endpoint.id
  referenced_security_group_id = each.value
  from_port                    = 443
  to_port                      = 443
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "lambda_secrets" {
  security_group_id            = aws_security_group.lambda.id
  referenced_security_group_id = aws_security_group.secrets_endpoint.id
  from_port                    = 443
  to_port                      = 443
  ip_protocol                  = "tcp"
}

resource "aws_vpc_endpoint" "secrets" {
  vpc_id              = aws_vpc.archive.id
  service_name        = "com.amazonaws.eu-central-1.secretsmanager"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = [for subnet in aws_subnet.private : subnet.id]
  security_group_ids  = [aws_security_group.secrets_endpoint.id]
  private_dns_enabled = true
}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.archive.id
  service_name      = "com.amazonaws.eu-central-1.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [for route in aws_route_table.private : route.id]
}

resource "aws_vpc_security_group_egress_rule" "lambda_s3" {
  security_group_id = aws_security_group.lambda.id
  prefix_list_id    = aws_vpc_endpoint.s3.prefix_list_id
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
}

resource "aws_db_subnet_group" "archive" {
  name       = var.project_name
  subnet_ids = [for subnet in aws_subnet.private : subnet.id]
}

resource "aws_db_instance" "archive" {
  identifier                  = var.project_name
  engine                      = "postgres"
  engine_version              = "15"
  instance_class              = "db.t3.micro"
  allocated_storage           = 20
  max_allocated_storage       = 100
  storage_type                = "gp3"
  storage_encrypted           = true
  db_name                     = "archive"
  username                    = "archive_admin"
  manage_master_user_password = true
  port                        = 5432
  db_subnet_group_name        = aws_db_subnet_group.archive.name
  vpc_security_group_ids      = [aws_security_group.rds.id]
  publicly_accessible         = false
  multi_az                    = false
  backup_retention_period     = 7
  auto_minor_version_upgrade  = true
  deletion_protection         = !var.allow_data_destroy
  skip_final_snapshot         = var.allow_data_destroy
  final_snapshot_identifier   = var.allow_data_destroy ? null : "${var.project_name}-final"
}

resource "aws_s3_bucket" "archive" {
  bucket        = "${var.project_name}-${data.aws_caller_identity.current.account_id}-eu-central-1"
  force_destroy = var.allow_data_destroy
}

resource "aws_s3_bucket_public_access_block" "archive" {
  bucket                  = aws_s3_bucket.archive.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "archive" {
  bucket = aws_s3_bucket.archive.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "archive" {
  bucket = aws_s3_bucket.archive.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_policy" "tls" {
  bucket = aws_s3_bucket.archive.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.archive.arn, "${aws_s3_bucket.archive.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
}

resource "aws_s3_bucket_cors_configuration" "archive" {
  bucket = aws_s3_bucket.archive.id

  cors_rule {
    allowed_methods = ["PUT", "GET", "HEAD"]
    allowed_origins = ["http://${aws_lb.archive.dns_name}", "http://localhost:8501", "http://127.0.0.1:8501"]
    allowed_headers = ["Content-Type"]
    expose_headers  = ["ETag"]
    max_age_seconds = 900
  }
}

resource "aws_s3_object" "application" {
  bucket       = aws_s3_bucket.archive.id
  key          = "releases/application-${local.app_sha256}.zip"
  source       = local.app_zip
  source_hash  = local.app_sha256
  content_type = "application/zip"

  lifecycle {
    create_before_destroy = true
  }

  depends_on = [aws_s3_bucket_ownership_controls.archive, aws_s3_bucket_server_side_encryption_configuration.archive]
}

resource "aws_iam_role" "ec2_role" {
  name = "${var.project_name}-ec2"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "ec2_runtime" {
  name = "archive-runtime"
  role = aws_iam_role.ec2_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:GetObject"]
        Resource = "${aws_s3_bucket.archive.arn}/jegyzetek/*"
      },
      {
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${aws_s3_bucket.archive.arn}/releases/*"
      },
      {
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = [aws_db_instance.archive.master_user_secret[0].secret_arn, aws_secretsmanager_secret.streamlit.arn]
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "ec2_ssm" {
  role       = aws_iam_role.ec2_role.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ec2" {
  name = "${var.project_name}-ec2"
  role = aws_iam_role.ec2_role.name
}

resource "aws_iam_role" "lambda_role" {
  name = "${var.project_name}-lambda"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_vpc" {
  role       = aws_iam_role.lambda_role.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy" "lambda_runtime" {
  name = "archive-runtime"
  role = aws_iam_role.lambda_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${aws_s3_bucket.archive.arn}/jegyzetek/*"
      },
      {
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = aws_db_instance.archive.master_user_secret[0].secret_arn
      }
    ]
  })
}

resource "aws_cloudwatch_log_group" "worker" {
  name              = "/aws/lambda/${local.runtime_name}"
  retention_in_days = 30
}

resource "aws_lambda_function" "worker" {
  function_name                  = local.runtime_name
  role                           = aws_iam_role.lambda_role.arn
  handler                        = "lambda_function.lambda_handler"
  runtime                        = "python3.11"
  architectures                  = ["x86_64"]
  filename                       = local.lambda_zip
  source_code_hash               = filebase64sha256(local.lambda_zip)
  timeout                        = 90
  memory_size                    = 1024
  reserved_concurrent_executions = 5

  vpc_config {
    subnet_ids         = [for subnet in aws_subnet.private : subnet.id]
    security_group_ids = [aws_security_group.lambda.id]
  }

  environment {
    variables = {
      DB_HOST       = aws_db_instance.archive.address
      DB_PORT       = tostring(aws_db_instance.archive.port)
      DB_NAME       = aws_db_instance.archive.db_name
      DB_USER       = aws_db_instance.archive.username
      DB_SSLMODE    = "require"
      DB_SECRET_ARN = aws_db_instance.archive.master_user_secret[0].secret_arn
      S3_BUCKET     = aws_s3_bucket.archive.bucket
    }
  }

  depends_on = [
    aws_iam_role_policy_attachment.lambda_vpc,
    aws_iam_role_policy.lambda_runtime,
    aws_cloudwatch_log_group.worker,
    aws_vpc_security_group_egress_rule.lambda_s3,
    aws_vpc_security_group_egress_rule.lambda_secrets,
    aws_vpc_security_group_ingress_rule.secrets,
    aws_vpc_endpoint.secrets,
    aws_vpc_security_group_ingress_rule.postgres,
    aws_vpc_security_group_egress_rule.to_postgres,
    aws_route_table_association.private,
  ]
}

resource "aws_lambda_permission" "s3" {
  statement_id   = "AllowArchiveObjectCreated"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.worker.function_name
  principal      = "s3.amazonaws.com"
  source_arn     = aws_s3_bucket.archive.arn
  source_account = data.aws_caller_identity.current.account_id
}

resource "aws_s3_bucket_notification" "pdf" {
  bucket = aws_s3_bucket.archive.id

  lambda_function {
    lambda_function_arn = aws_lambda_function.worker.arn
    events              = ["s3:ObjectCreated:*"]
    filter_prefix       = "jegyzetek/"
    filter_suffix       = ".pdf"
  }

  depends_on = [aws_lambda_permission.s3]
}

resource "aws_lb" "archive" {
  name                       = var.project_name
  internal                   = false
  load_balancer_type         = "application"
  subnets                    = [for subnet in aws_subnet.public : subnet.id]
  security_groups            = [aws_security_group.alb.id]
  idle_timeout               = 120
  drop_invalid_header_fields = true

  depends_on = [aws_route_table_association.public]
}

resource "aws_lb_target_group" "tg_frontend" {
  name        = "${var.project_name}-frontend"
  port        = 8501
  protocol    = "HTTP"
  target_type = "instance"
  vpc_id      = aws_vpc.archive.id

  health_check {
    path    = "/_stcore/health"
    matcher = "200"
  }

  stickiness {
    type            = "lb_cookie"
    enabled         = true
    cookie_duration = 86400
  }
}

resource "aws_lb_target_group" "tg_backend" {
  name        = "${var.project_name}-backend"
  port        = 8000
  protocol    = "HTTP"
  target_type = "instance"
  vpc_id      = aws_vpc.archive.id

  health_check {
    path    = "/api/health"
    matcher = "200"
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.archive.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.tg_frontend.arn
  }
}

resource "aws_lb_listener_rule" "api" {
  listener_arn = aws_lb_listener.http.arn
  priority     = 100

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.tg_backend.arn
  }

  condition {
    path_pattern {
      values = ["/api/*", "/health"]
    }
  }
}

resource "random_password" "streamlit" {
  length  = 48
  special = false
}

resource "aws_secretsmanager_secret" "streamlit" {
  name_prefix             = "${var.project_name}-streamlit-"
  recovery_window_in_days = var.allow_data_destroy ? 0 : 7
}

resource "aws_secretsmanager_secret_version" "streamlit" {
  secret_id     = aws_secretsmanager_secret.streamlit.id
  secret_string = random_password.streamlit.result
}

resource "aws_launch_template" "archive" {
  name_prefix   = "${var.project_name}-"
  image_id      = data.aws_ssm_parameter.al2023.value
  instance_type = "t3.small"

  vpc_security_group_ids = [aws_security_group.ec2.id]

  iam_instance_profile {
    name = aws_iam_instance_profile.ec2.name
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  block_device_mappings {
    device_name = "/dev/xvda"

    ebs {
      encrypted             = true
      volume_type           = "gp3"
      volume_size           = 20
      delete_on_termination = true
    }
  }

  user_data = base64encode(templatefile("${path.module}/user_data.sh", {
    bucket               = aws_s3_bucket.archive.bucket
    app_key              = aws_s3_object.application.key
    app_sha256           = local.app_sha256
    db_host              = aws_db_instance.archive.address
    db_port              = aws_db_instance.archive.port
    db_name              = aws_db_instance.archive.db_name
    db_user              = aws_db_instance.archive.username
    db_secret_arn        = aws_db_instance.archive.master_user_secret[0].secret_arn
    streamlit_secret_arn = aws_secretsmanager_secret.streamlit.arn
    alb_dns              = aws_lb.archive.dns_name
  }))

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "${var.project_name}-docker" }
  }
}

resource "aws_autoscaling_group" "archive" {
  name                      = var.project_name
  min_size                  = 2
  desired_capacity          = 2
  max_size                  = 4
  vpc_zone_identifier       = [for subnet in aws_subnet.private : subnet.id]
  health_check_type         = "ELB"
  health_check_grace_period = 900
  default_instance_warmup   = 300
  min_elb_capacity          = 2
  wait_for_capacity_timeout = "25m"
  target_group_arns         = [aws_lb_target_group.tg_frontend.arn, aws_lb_target_group.tg_backend.arn]

  launch_template {
    id      = aws_launch_template.archive.id
    version = tostring(aws_launch_template.archive.latest_version)
  }

  instance_refresh {
    strategy = "Rolling"

    preferences {
      instance_warmup        = 300
      min_healthy_percentage = 100
      max_healthy_percentage = 200
    }
  }

  lifecycle {
    ignore_changes = [desired_capacity]
  }

  depends_on = [
    aws_lb_listener_rule.api,
    aws_vpc_security_group_egress_rule.alb_to_app,
    aws_vpc_security_group_ingress_rule.app_from_alb,
    aws_route_table_association.private,
    aws_vpc_endpoint.s3,
    aws_vpc_endpoint.secrets,
    aws_vpc_security_group_egress_rule.ec2_https,
    aws_vpc_security_group_ingress_rule.secrets,
    aws_vpc_security_group_ingress_rule.postgres,
    aws_vpc_security_group_egress_rule.to_postgres,
    aws_iam_role_policy.ec2_runtime,
    aws_iam_role_policy_attachment.ec2_ssm,
    aws_secretsmanager_secret_version.streamlit,
    aws_s3_bucket_notification.pdf,
  ]
}

resource "aws_autoscaling_policy" "cpu" {
  name                   = "${var.project_name}-cpu"
  autoscaling_group_name = aws_autoscaling_group.archive.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    target_value = 65

    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }
  }
}

output "portal_url" {
  value = "http://${aws_lb.archive.dns_name}"
}

output "api_health_url" {
  value = "http://${aws_lb.archive.dns_name}/api/health"
}

output "s3_bucket" {
  value = aws_s3_bucket.archive.bucket
}

output "lambda_name" {
  value = aws_lambda_function.worker.function_name
}
