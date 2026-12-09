output "artifact_registry_repository" {
  value = google_artifact_registry_repository.container.name
}

output "image_uri_example" {
  value = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.container.repository_id}/${var.service_name}:demo"
}

output "cloud_run_uri" {
  value = var.deploy_service ? google_cloud_run_v2_service.api[0].uri : null
}

output "cloud_sql_connection_name" {
  value = google_sql_database_instance.postgres.connection_name
}

output "pubsub_topic" {
  value = google_pubsub_topic.accepted_orders.id
}

output "orderbridge_cloud_run_uri" {
  value = var.enable_orderbridge_subscriber ? google_cloud_run_v2_service.orderbridge[0].uri : null
}

output "pubsub_push_subscription" {
  value = var.enable_orderbridge_subscriber ? google_pubsub_subscription.accepted_orders_push[0].name : null
}
