locals {
  name = "revenue-ops-demo"
  tags = {
    Application = "revenue-operations"
  }
  subnet_layout = {
    public_a   = { az = 0, netnum = 0 }
    public_b   = { az = 1, netnum = 1 }
    app_a      = { az = 0, netnum = 10 }
    app_b      = { az = 1, netnum = 11 }
    database_a = { az = 0, netnum = 20 }
    database_b = { az = 1, netnum = 21 }
  }
  public_subnet_keys   = ["public_a", "public_b"]
  app_subnet_keys      = ["app_a", "app_b"]
  database_subnet_keys = ["database_a", "database_b"]
  task_environment = {
    HOST       = "0.0.0.0"
    PORT       = "8080"
    AWS_REGION = var.region
    PGHOST     = aws_db_instance.postgres.address
    PGPORT     = tostring(aws_db_instance.postgres.port)
    PGSSLMODE  = "verify-full"
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

resource "terraform_data" "deployment_guard" {
  input = var.deploy_services

  lifecycle {
    precondition {
      condition = !var.deploy_services || (
        length(trimspace(var.aegisrev_image)) > 0 &&
        length(trimspace(var.orderbridge_image)) > 0 &&
        length(trimspace(var.alb_certificate_arn)) > 0
      )
      error_message = "Set both immutable image URIs and an ACM certificate ARN before enabling ECS services."
    }
    precondition {
      condition     = length(data.aws_availability_zones.available.names) >= 2
      error_message = "The selected region must have at least two available Availability Zones."
    }
  }
}

resource "aws_vpc" "app" {
  cidr_block           = "10.60.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = merge(local.tags, { Name = "${local.name}-vpc" })
}

resource "aws_internet_gateway" "app" {
  vpc_id = aws_vpc.app.id
  tags   = merge(local.tags, { Name = "${local.name}-igw" })
}

resource "aws_subnet" "network" {
  for_each = local.subnet_layout

  vpc_id                  = aws_vpc.app.id
  availability_zone       = data.aws_availability_zones.available.names[each.value.az]
  cidr_block              = cidrsubnet(aws_vpc.app.cidr_block, 8, each.value.netnum)
  map_public_ip_on_launch = startswith(each.key, "public_")
  tags                    = merge(local.tags, { Name = "${local.name}-${replace(each.key, "_", "-")}" })
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.app.id
  tags   = merge(local.tags, { Name = "${local.name}-public" })
}

resource "aws_route" "public_internet" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.app.id
}

resource "aws_route_table_association" "public" {
  for_each       = toset(local.public_subnet_keys)
  subnet_id      = aws_subnet.network[each.value].id
  route_table_id = aws_route_table.public.id
}

resource "aws_eip" "nat" {
  domain = "vpc"
  tags   = merge(local.tags, { Name = "${local.name}-nat" })
}

resource "aws_nat_gateway" "app" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.network["public_a"].id
  depends_on    = [aws_internet_gateway.app]
  tags          = merge(local.tags, { Name = "${local.name}-nat" })
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.app.id
  tags   = merge(local.tags, { Name = "${local.name}-private" })
}

resource "aws_route" "private_egress" {
  route_table_id         = aws_route_table.private.id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.app.id
}

resource "aws_route_table_association" "application" {
  for_each       = toset(local.app_subnet_keys)
  subnet_id      = aws_subnet.network[each.value].id
  route_table_id = aws_route_table.private.id
}

resource "aws_route_table_association" "database" {
  for_each       = toset(local.database_subnet_keys)
  subnet_id      = aws_subnet.network[each.value].id
  route_table_id = aws_route_table.database.id
}

resource "aws_route_table" "database" {
  vpc_id = aws_vpc.app.id
  tags   = merge(local.tags, { Name = "${local.name}-database-isolated" })
}

resource "aws_security_group" "alb" {
  name        = "${local.name}-alb"
  description = "Public HTTPS ingress for AegisRev only."
  vpc_id      = aws_vpc.app.id
  tags        = local.tags

  ingress {
    description = "HTTP redirect to HTTPS"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  ingress {
    description = "Public HTTPS webhook and authenticated status API"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  egress {
    description = "Forward to AegisRev tasks"
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    cidr_blocks = [aws_vpc.app.cidr_block]
  }
}

resource "aws_security_group" "aegisrev_tasks" {
  name        = "${local.name}-aegisrev"
  description = "Private AegisRev tasks; inbound only from the application load balancer."
  vpc_id      = aws_vpc.app.id
  tags        = local.tags

  ingress {
    description     = "ALB to AegisRev HTTP listener"
    from_port       = 8080
    to_port         = 8080
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }
  egress {
    description = "AWS APIs through NAT and database connectivity"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "orderbridge_tasks" {
  name        = "${local.name}-orderbridge"
  description = "Private SQS polling tasks; no inbound network listener is exposed."
  vpc_id      = aws_vpc.app.id
  tags        = local.tags

  egress {
    description = "AWS APIs and database connectivity through NAT"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "database" {
  name        = "${local.name}-postgres"
  description = "Private PostgreSQL ingress from application tasks only."
  vpc_id      = aws_vpc.app.id
  tags        = local.tags

  ingress {
    description     = "AegisRev PostgreSQL TLS connection"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.aegisrev_tasks.id]
  }
  ingress {
    description     = "OrderBridge PostgreSQL TLS connection"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.orderbridge_tasks.id]
  }
}

resource "aws_db_subnet_group" "postgres" {
  name       = "${local.name}-postgres"
  subnet_ids = [for key in local.database_subnet_keys : aws_subnet.network[key].id]
  tags       = local.tags
}

resource "aws_db_parameter_group" "postgres" {
  name        = "${local.name}-postgres16"
  family      = "postgres16"
  description = "Require TLS for PostgreSQL client connections."
  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "immediate"
  }
  tags = local.tags
}

resource "random_id" "snapshot_suffix" {
  byte_length = 4
}

resource "aws_db_instance" "postgres" {
  identifier                   = "${local.name}-postgres"
  engine                       = "postgres"
  engine_version               = "16"
  instance_class               = var.db_instance_class
  allocated_storage            = 20
  max_allocated_storage        = 100
  storage_type                 = "gp3"
  storage_encrypted            = true
  db_name                      = "aegisrev"
  username                     = "db_admin"
  manage_master_user_password  = true
  port                         = 5432
  db_subnet_group_name         = aws_db_subnet_group.postgres.name
  vpc_security_group_ids       = [aws_security_group.database.id]
  parameter_group_name         = aws_db_parameter_group.postgres.name
  publicly_accessible          = false
  multi_az                     = var.db_multi_az
  deletion_protection          = var.db_deletion_protection
  backup_retention_period      = 7
  backup_window                = "18:00-18:30"
  maintenance_window           = "sun:19:00-sun:19:30"
  auto_minor_version_upgrade   = true
  copy_tags_to_snapshot        = true
  performance_insights_enabled = false
  skip_final_snapshot          = false
  final_snapshot_identifier    = "${local.name}-final-${random_id.snapshot_suffix.hex}"
  apply_immediately            = false
  tags                         = local.tags

}

resource "aws_sqs_queue" "dead_letter" {
  name                      = "orderbridge-order-accepted-dlq"
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true
  redrive_allow_policy = jsonencode({
    redrivePermission = "byQueue"
    sourceQueueArns = [
      "arn:${data.aws_partition.current.partition}:sqs:${var.region}:${data.aws_caller_identity.current.account_id}:aegisrev-order-accepted"
    ]
  })
  tags = merge(local.tags, { Name = "orderbridge-order-accepted-dlq" })
}

resource "aws_sqs_queue" "accepted_orders" {
  name                       = "aegisrev-order-accepted"
  visibility_timeout_seconds = 120
  message_retention_seconds  = 345600
  receive_wait_time_seconds  = 20
  sqs_managed_sse_enabled    = true
  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.dead_letter.arn
    maxReceiveCount     = 5
  })
  tags = merge(local.tags, { Name = "aegisrev-order-accepted" })
}

resource "aws_ecr_repository" "aegisrev" {
  name                 = "aegisrev-intake"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = false
  image_scanning_configuration {
    scan_on_push = true
  }
  encryption_configuration {
    encryption_type = "AES256"
  }
  tags = local.tags
}

resource "aws_ecr_repository" "orderbridge" {
  name                 = "orderbridge-consumer"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = false
  image_scanning_configuration {
    scan_on_push = true
  }
  encryption_configuration {
    encryption_type = "AES256"
  }
  tags = local.tags
}

resource "aws_cloudwatch_log_group" "aegisrev" {
  name              = "/ecs/${local.name}/aegisrev"
  retention_in_days = 14
  tags              = local.tags
}

resource "aws_cloudwatch_log_group" "orderbridge" {
  name              = "/ecs/${local.name}/orderbridge"
  retention_in_days = 14
  tags              = local.tags
}

resource "aws_secretsmanager_secret" "aegisrev_database_password" {
  name                    = "${local.name}/aegisrev/database-password"
  recovery_window_in_days = 7
  tags                    = local.tags
}

resource "aws_secretsmanager_secret" "webhook_secret" {
  name                    = "${local.name}/aegisrev/webhook-secret"
  recovery_window_in_days = 7
  tags                    = local.tags
}

resource "aws_secretsmanager_secret" "status_api_token" {
  name                    = "${local.name}/aegisrev/status-api-token"
  recovery_window_in_days = 7
  tags                    = local.tags
}

resource "aws_secretsmanager_secret" "orderbridge_database_password" {
  name                    = "${local.name}/orderbridge/database-password"
  recovery_window_in_days = 7
  tags                    = local.tags
}

resource "aws_ecs_cluster" "app" {
  name = local.name
  setting {
    name  = "containerInsights"
    value = "disabled"
  }
  tags = local.tags
}

resource "aws_ecs_cluster_capacity_providers" "app" {
  cluster_name       = aws_ecs_cluster.app.name
  capacity_providers = ["FARGATE"]
  default_capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
  }
}

data "aws_iam_policy_document" "ecs_tasks_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "aegisrev_execution" {
  name               = "${local.name}-aegisrev-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume_role.json
  tags               = local.tags
}

resource "aws_iam_role" "orderbridge_execution" {
  name               = "${local.name}-orderbridge-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume_role.json
  tags               = local.tags
}

resource "aws_iam_role" "aegisrev_task" {
  name               = "${local.name}-aegisrev-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume_role.json
  tags               = local.tags
}

resource "aws_iam_role" "orderbridge_task" {
  name               = "${local.name}-orderbridge-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume_role.json
  tags               = local.tags
}

resource "aws_iam_role_policy" "aegisrev_execution" {
  name = "${local.name}-aegisrev-execution"
  role = aws_iam_role.aegisrev_execution.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = "*" },
      { Effect = "Allow", Action = ["ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer"], Resource = aws_ecr_repository.aegisrev.arn },
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "${aws_cloudwatch_log_group.aegisrev.arn}:*" },
      { Effect = "Allow", Action = ["secretsmanager:GetSecretValue"], Resource = [aws_secretsmanager_secret.aegisrev_database_password.arn, aws_secretsmanager_secret.webhook_secret.arn, aws_secretsmanager_secret.status_api_token.arn] }
    ]
  })
}

resource "aws_iam_role_policy" "orderbridge_execution" {
  name = "${local.name}-orderbridge-execution"
  role = aws_iam_role.orderbridge_execution.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = "*" },
      { Effect = "Allow", Action = ["ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer"], Resource = aws_ecr_repository.orderbridge.arn },
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "${aws_cloudwatch_log_group.orderbridge.arn}:*" },
      { Effect = "Allow", Action = ["secretsmanager:GetSecretValue"], Resource = aws_secretsmanager_secret.orderbridge_database_password.arn }
    ]
  })
}

resource "aws_iam_role_policy" "aegisrev_task" {
  name = "${local.name}-aegisrev-sqs-send"
  role = aws_iam_role.aegisrev_task.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = ["sqs:SendMessage"], Resource = aws_sqs_queue.accepted_orders.arn }]
  })
}

resource "aws_iam_role_policy" "orderbridge_task" {
  name = "${local.name}-orderbridge-sqs-consume"
  role = aws_iam_role.orderbridge_task.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes"]
      Resource = aws_sqs_queue.accepted_orders.arn
    }]
  })
}

resource "aws_lb" "aegisrev" {
  count                      = var.deploy_services ? 1 : 0
  name                       = "aegisrev-webhook"
  internal                   = false
  load_balancer_type         = "application"
  security_groups            = [aws_security_group.alb.id]
  subnets                    = [for key in local.public_subnet_keys : aws_subnet.network[key].id]
  drop_invalid_header_fields = true
  tags                       = local.tags
  depends_on                 = [terraform_data.deployment_guard]
}

resource "aws_lb_target_group" "aegisrev" {
  count       = var.deploy_services ? 1 : 0
  name        = "aegisrev-intake"
  port        = 8080
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = aws_vpc.app.id
  health_check {
    enabled             = true
    path                = "/v1/operations/00000000-0000-0000-0000-000000000000"
    matcher             = "401"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
  tags = local.tags
}

resource "aws_lb_listener" "http" {
  count             = var.deploy_services ? 1 : 0
  load_balancer_arn = aws_lb.aegisrev[0].arn
  port              = 80
  protocol          = "HTTP"
  default_action {
    type = "redirect"
    redirect {
      port        = "443"
      protocol    = "HTTPS"
      status_code = "HTTP_301"
    }
  }
}

resource "aws_lb_listener" "https" {
  count             = var.deploy_services ? 1 : 0
  load_balancer_arn = aws_lb.aegisrev[0].arn
  port              = 443
  protocol          = "HTTPS"
  certificate_arn   = var.alb_certificate_arn
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  default_action {
    type = "fixed-response"
    fixed_response {
      content_type = "application/json"
      message_body = "{\"error\":\"not_found\"}"
      status_code  = "404"
    }
  }
}

resource "aws_lb_listener_rule" "webhook" {
  count        = var.deploy_services ? 1 : 0
  listener_arn = aws_lb_listener.https[0].arn
  priority     = 100
  condition {
    path_pattern { values = ["/v1/webhooks/crm/deals-won"] }
  }
  condition {
    http_request_method { values = ["POST"] }
  }
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.aegisrev[0].arn
  }
}

resource "aws_lb_listener_rule" "operation_status" {
  count        = var.deploy_services ? 1 : 0
  listener_arn = aws_lb_listener.https[0].arn
  priority     = 110
  condition {
    path_pattern { values = ["/v1/operations/*"] }
  }
  condition {
    http_request_method { values = ["GET"] }
  }
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.aegisrev[0].arn
  }
}

resource "aws_ecs_task_definition" "aegisrev" {
  count                    = var.deploy_services ? 1 : 0
  family                   = "${local.name}-aegisrev"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "512"
  memory                   = "1024"
  execution_role_arn       = aws_iam_role.aegisrev_execution.arn
  task_role_arn            = aws_iam_role.aegisrev_task.arn
  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }
  container_definitions = jsonencode([{
    name      = "aegisrev"
    image     = var.aegisrev_image
    essential = true
    environment = [
      for key, value in merge(local.task_environment, {
        PGDATABASE               = "aegisrev"
        PGUSER                   = "aegisrev_app"
        OUTBOX_PUBLISHER_ENABLED = "true"
        OUTBOX_PROVIDER          = "aws-sqs"
        SQS_QUEUE_URL            = aws_sqs_queue.accepted_orders.url
      }) : { name = key, value = value }
    ]
    secrets = [
      { name = "PGPASSWORD", valueFrom = aws_secretsmanager_secret.aegisrev_database_password.arn },
      { name = "WEBHOOK_SECRET", valueFrom = aws_secretsmanager_secret.webhook_secret.arn },
      { name = "STATUS_API_TOKEN", valueFrom = aws_secretsmanager_secret.status_api_token.arn }
    ]
    healthCheck = {
      command     = ["CMD-SHELL", "node -e \"const s=require('node:net').connect(8080,'127.0.0.1');s.on('connect',()=>{s.end();process.exit(0)});s.on('error',()=>process.exit(1))\""]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 20
    }
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.aegisrev.name
        "awslogs-region"        = var.region
        "awslogs-stream-prefix" = "app"
      }
    }
  }])
  tags = local.tags
  depends_on = [
    aws_iam_role_policy.aegisrev_execution,
    aws_iam_role_policy.aegisrev_task,
  ]
}

resource "aws_ecs_task_definition" "orderbridge" {
  count                    = var.deploy_services ? 1 : 0
  family                   = "${local.name}-orderbridge"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "512"
  memory                   = "1024"
  execution_role_arn       = aws_iam_role.orderbridge_execution.arn
  task_role_arn            = aws_iam_role.orderbridge_task.arn
  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }
  container_definitions = jsonencode([{
    name      = "orderbridge"
    image     = var.orderbridge_image
    essential = true
    environment = [
      for key, value in merge(local.task_environment, {
        PGDATABASE                     = "orderbridge"
        PGUSER                         = "orderbridge_app"
        SQS_QUEUE_URL                  = aws_sqs_queue.accepted_orders.url
        SQS_VISIBILITY_TIMEOUT_SECONDS = "120"
      }) : { name = key, value = value }
    ]
    command = ["node", "dist/integration/sqs-server.js"]
    secrets = [{ name = "PGPASSWORD", valueFrom = aws_secretsmanager_secret.orderbridge_database_password.arn }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.orderbridge.name
        "awslogs-region"        = var.region
        "awslogs-stream-prefix" = "app"
      }
    }
  }])
  tags = local.tags
  depends_on = [
    aws_iam_role_policy.orderbridge_execution,
    aws_iam_role_policy.orderbridge_task,
  ]
}

resource "aws_ecs_service" "aegisrev" {
  count                              = var.deploy_services ? 1 : 0
  name                               = "aegisrev-intake"
  cluster                            = aws_ecs_cluster.app.id
  task_definition                    = aws_ecs_task_definition.aegisrev[0].arn
  desired_count                      = var.service_desired_count
  launch_type                        = "FARGATE"
  platform_version                   = "LATEST"
  health_check_grace_period_seconds  = 60
  enable_execute_command             = false
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }
  network_configuration {
    subnets          = [for key in local.app_subnet_keys : aws_subnet.network[key].id]
    security_groups  = [aws_security_group.aegisrev_tasks.id]
    assign_public_ip = false
  }
  load_balancer {
    target_group_arn = aws_lb_target_group.aegisrev[0].arn
    container_name   = "aegisrev"
    container_port   = 8080
  }
  depends_on = [aws_lb_listener.https, aws_lb_listener_rule.webhook, aws_lb_listener_rule.operation_status]
  tags       = local.tags
}

resource "aws_ecs_service" "orderbridge" {
  count                              = var.deploy_services ? 1 : 0
  name                               = "orderbridge-consumer"
  cluster                            = aws_ecs_cluster.app.id
  task_definition                    = aws_ecs_task_definition.orderbridge[0].arn
  desired_count                      = var.service_desired_count
  launch_type                        = "FARGATE"
  platform_version                   = "LATEST"
  enable_execute_command             = false
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }
  network_configuration {
    subnets          = [for key in local.app_subnet_keys : aws_subnet.network[key].id]
    security_groups  = [aws_security_group.orderbridge_tasks.id]
    assign_public_ip = false
  }
  depends_on = [aws_ecs_cluster_capacity_providers.app]
  tags       = local.tags
}
