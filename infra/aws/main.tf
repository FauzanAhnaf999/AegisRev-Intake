module "stack" {
  source = "./stack"
  count  = var.enable_stack ? 1 : 0

  region                 = var.region
  deploy_services        = var.deploy_services
  aegisrev_image         = var.aegisrev_image
  orderbridge_image      = var.orderbridge_image
  alb_certificate_arn    = var.alb_certificate_arn
  db_instance_class      = var.db_instance_class
  db_multi_az            = var.db_multi_az
  db_deletion_protection = var.db_deletion_protection
  service_desired_count  = var.service_desired_count
}
