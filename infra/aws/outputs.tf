output "ecr_aegisrev_repository_url" {
  description = "Push the AegisRev image here before enabling services. Null while enable_stack=false."
  value       = var.enable_stack ? module.stack[0].ecr_aegisrev_repository_url : null
}

output "ecr_orderbridge_repository_url" {
  description = "Push the OrderBridge image here before enabling services. Null while enable_stack=false."
  value       = var.enable_stack ? module.stack[0].ecr_orderbridge_repository_url : null
}

output "sqs_queue_url" {
  description = "AegisRev sends accepted events here; OrderBridge consumes them."
  value       = var.enable_stack ? module.stack[0].sqs_queue_url : null
}

output "sqs_dead_letter_queue_url" {
  description = "Messages exceeding the retry receive count are retained here for operator review."
  value       = var.enable_stack ? module.stack[0].sqs_dead_letter_queue_url : null
}

output "rds_endpoint" {
  description = "Private PostgreSQL endpoint. Reach it only from the VPC."
  value       = var.enable_stack ? module.stack[0].rds_endpoint : null
}

output "rds_master_secret_arn" {
  description = "AWS-managed RDS master credential secret ARN; do not pass it into application tasks."
  value       = var.enable_stack ? module.stack[0].rds_master_secret_arn : null
}

output "rds_final_snapshot_identifier" {
  description = "Snapshot retained by RDS during destroy; delete separately after deciding it is no longer needed."
  value       = var.enable_stack ? module.stack[0].rds_final_snapshot_identifier : null
}

output "aegisrev_https_url" {
  description = "Public AegisRev HTTPS URL. Null until deploy_services=true."
  value       = var.enable_stack && var.deploy_services ? module.stack[0].aegisrev_https_url : null
}
