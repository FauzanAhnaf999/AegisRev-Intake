variable "enable_stack" {
  description = "Explicitly opt in to creating billable AWS resources. The default plan creates nothing."
  type        = bool
  default     = false
}

variable "region" {
  description = "AWS region for the demo. ap-southeast-1 (Singapore) is a nearby default for Indonesia."
  type        = string
  default     = "ap-southeast-1"
}

variable "deploy_services" {
  description = "Create the ECS Fargate services and public HTTPS ALB after images and secrets are ready."
  type        = bool
  default     = false
}

variable "aegisrev_image" {
  description = "Immutable AegisRev ECR image URI (prefer a digest) required only when deploy_services=true."
  type        = string
  default     = ""
}

variable "orderbridge_image" {
  description = "Immutable OrderBridge ECR image URI (prefer a digest) required only when deploy_services=true."
  type        = string
  default     = ""
}

variable "alb_certificate_arn" {
  description = "Existing ACM certificate ARN in this region for the public AegisRev HTTPS endpoint."
  type        = string
  default     = ""
}

variable "db_instance_class" {
  description = "RDS PostgreSQL instance class. Verify current regional pricing and availability before applying."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_multi_az" {
  description = "Enable Multi-AZ RDS for higher availability; incurs additional cost. Keep false only for a short-lived demo."
  type        = bool
  default     = false
}

variable "db_deletion_protection" {
  description = "Protect the RDS instance from accidental deletion. Set false and apply before terraform destroy."
  type        = bool
  default     = true
}

variable "service_desired_count" {
  description = "Desired ECS task count per service when deployment is enabled."
  type        = number
  default     = 1
  validation {
    condition     = var.service_desired_count >= 1 && var.service_desired_count <= 10 && floor(var.service_desired_count) == var.service_desired_count
    error_message = "service_desired_count must be a whole number from 1 through 10."
  }
}
