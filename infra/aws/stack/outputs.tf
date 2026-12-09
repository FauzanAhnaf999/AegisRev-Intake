output "ecr_aegisrev_repository_url" {
  value = aws_ecr_repository.aegisrev.repository_url
}

output "ecr_orderbridge_repository_url" {
  value = aws_ecr_repository.orderbridge.repository_url
}

output "sqs_queue_url" {
  value = aws_sqs_queue.accepted_orders.url
}

output "sqs_dead_letter_queue_url" {
  value = aws_sqs_queue.dead_letter.url
}

output "rds_endpoint" {
  value = aws_db_instance.postgres.address
}

output "rds_master_secret_arn" {
  value = aws_db_instance.postgres.master_user_secret[0].secret_arn
}

output "rds_final_snapshot_identifier" {
  value = aws_db_instance.postgres.final_snapshot_identifier
}

output "aegisrev_https_url" {
  value = var.deploy_services ? "https://${aws_lb.aegisrev[0].dns_name}" : null
}

output "application_secret_arns" {
  description = "Create versions out-of-band after provisioning; Terraform stores secret containers only."
  value = {
    aegisrev_database_password    = aws_secretsmanager_secret.aegisrev_database_password.arn
    webhook_secret                = aws_secretsmanager_secret.webhook_secret.arn
    status_api_token              = aws_secretsmanager_secret.status_api_token.arn
    orderbridge_database_password = aws_secretsmanager_secret.orderbridge_database_password.arn
  }
}
