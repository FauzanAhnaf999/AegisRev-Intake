variable "project_id" {
  description = "Existing Google Cloud project used for this disposable demo."
  type        = string
}

variable "confirm_billable_resources" {
  description = "Explicit cost acknowledgment required before Terraform can create the VPC, private service networking, and Cloud SQL resources."
  type        = bool
  default     = false
}

variable "region" {
  description = "Region for Cloud Run, Artifact Registry, and Cloud SQL."
  type        = string
  default     = "asia-southeast2"
}

variable "service_name" {
  type    = string
  default = "aegisrev-intake"
}

variable "image" {
  description = "Immutable Artifact Registry image URI, including a tag or digest. Build and push it before apply."
  type        = string
  default     = ""
}

variable "deploy_service" {
  description = "Enable after the container image and secret versions exist. First apply infrastructure with this false."
  type        = bool
  default     = false
}

variable "enable_pubsub_publisher" {
  description = "Enable the outbox publisher only when the OrderBridge Cloud Run push subscriber is enabled."
  type        = bool
  default     = false
}

variable "enable_orderbridge_subscriber" {
  description = "Deploy the authenticated OrderBridge Pub/Sub push consumer. Requires the OrderBridge image and its database secret version."
  type        = bool
  default     = false
}

variable "orderbridge_image" {
  description = "Immutable OrderBridge consumer image URI in Artifact Registry."
  type        = string
  default     = ""
}

variable "orderbridge_db_name" {
  type    = string
  default = "orderbridge"
}

variable "orderbridge_db_user" {
  type    = string
  default = "orderbridge_app"
}

variable "orderbridge_service_name" {
  type    = string
  default = "orderbridge-consumer"
}

variable "db_tier" {
  description = "Cloud SQL tier. Use a low-cost tier only for a short-lived demo; verify regional availability and current pricing."
  type        = string
  default     = "db-custom-1-3840"
}

variable "db_name" {
  type    = string
  default = "aegisrev"
}

variable "db_user" {
  type    = string
  default = "aegisrev_app"
}

variable "allow_unauthenticated" {
  description = "Expose the signed CRM webhook publicly. Keep false unless an external sender must reach it; the app still requires HMAC signatures. Review operation-status access before public exposure."
  type        = bool
  default     = false
}
