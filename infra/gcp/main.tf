locals {
  apis = toset([
    "artifactregistry.googleapis.com",
    "cloudbuild.googleapis.com",
    "compute.googleapis.com",
    "run.googleapis.com",
    "sqladmin.googleapis.com",
    "secretmanager.googleapis.com",
    "pubsub.googleapis.com",
    "servicenetworking.googleapis.com",
  ])
  labels = { app = "aegisrev-intake", environment = "demo" }
}

resource "google_project_service" "enabled" {
  for_each           = local.apis
  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

# Cloud SQL stays on private IP. Cloud Run uses Direct VPC egress for private
# ranges, while public internet egress remains on Google's serverless path.
resource "google_compute_network" "app" {
  project                 = var.project_id
  name                    = "aegisrev-demo"
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"
  depends_on              = [google_project_service.enabled]
}

resource "google_compute_subnetwork" "run" {
  project       = var.project_id
  name          = "aegisrev-run-${var.region}"
  region        = var.region
  network       = google_compute_network.app.id
  ip_cidr_range = "10.20.0.0/24"
  purpose       = "PRIVATE"
  log_config {
    aggregation_interval = "INTERVAL_10_MIN"
    flow_sampling        = 0.5
    metadata             = "INCLUDE_ALL_METADATA"
  }
}

resource "google_compute_global_address" "private_services" {
  project       = var.project_id
  name          = "aegisrev-private-services"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 16
  network       = google_compute_network.app.id
}

resource "google_service_networking_connection" "private_services" {
  network                 = google_compute_network.app.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.private_services.name]
  depends_on              = [google_project_service.enabled]
}

resource "google_artifact_registry_repository" "container" {
  project       = var.project_id
  location      = var.region
  repository_id = "aegisrev"
  description   = "AegisRev Intake demo container images"
  format        = "DOCKER"
  labels        = local.labels
  depends_on    = [google_project_service.enabled]
}

resource "google_pubsub_topic" "accepted_orders" {
  project                    = var.project_id
  name                       = "aegisrev-order-accepted"
  message_retention_duration = "604800s"
  labels                     = local.labels
  depends_on                 = [google_project_service.enabled]
}

resource "google_pubsub_topic" "accepted_orders_dead_letter" {
  project                    = var.project_id
  name                       = "orderbridge-order-accepted-dlq"
  message_retention_duration = "1209600s"
  labels                     = merge(local.labels, { app = "orderbridge" })
  depends_on                 = [google_project_service.enabled]
}

resource "google_sql_database_instance" "postgres" {
  project             = var.project_id
  name                = "aegisrev-postgres"
  region              = var.region
  database_version    = "POSTGRES_15"
  deletion_protection = true
  settings {
    tier              = var.db_tier
    availability_type = "ZONAL"
    disk_type         = "PD_SSD"
    disk_size         = 10
    disk_autoresize   = true
    backup_configuration {
      enabled                        = true
      point_in_time_recovery_enabled = false
    }
    ip_configuration {
      ipv4_enabled    = false
      private_network = google_compute_network.app.id
      ssl_mode        = "ENCRYPTED_ONLY"
    }
    user_labels = local.labels
  }
  depends_on = [google_service_networking_connection.private_services]
}

resource "google_sql_database" "aegisrev" {
  project  = var.project_id
  name     = var.db_name
  instance = google_sql_database_instance.postgres.name
}

resource "google_sql_database" "orderbridge" {
  project  = var.project_id
  name     = var.orderbridge_db_name
  instance = google_sql_database_instance.postgres.name
}

# Create secret containers only. Add secret versions through Secret Manager after
# apply; Terraform never receives secret plaintext and does not place it in state.
resource "google_secret_manager_secret" "db_password" {
  project   = var.project_id
  secret_id = "aegisrev-db-password"
  replication {
    auto {}
  }
  labels     = local.labels
  depends_on = [google_project_service.enabled]
}

resource "google_secret_manager_secret" "webhook_secret" {
  project   = var.project_id
  secret_id = "aegisrev-webhook-secret"
  replication {
    auto {}
  }
  labels     = local.labels
  depends_on = [google_project_service.enabled]
}

resource "google_secret_manager_secret" "status_api_token" {
  project   = var.project_id
  secret_id = "aegisrev-status-api-token"
  replication {
    auto {}
  }
  labels     = local.labels
  depends_on = [google_project_service.enabled]
}

resource "google_secret_manager_secret" "orderbridge_db_password" {
  project   = var.project_id
  secret_id = "orderbridge-db-password"
  replication {
    auto {}
  }
  labels     = merge(local.labels, { app = "orderbridge" })
  depends_on = [google_project_service.enabled]
}

resource "google_service_account" "run" {
  project      = var.project_id
  account_id   = "aegisrev-run"
  display_name = "AegisRev Intake Cloud Run runtime"
}

resource "google_service_account" "orderbridge_run" {
  project      = var.project_id
  account_id   = "orderbridge-consumer"
  display_name = "OrderBridge Pub/Sub consumer runtime"
}

resource "google_service_account" "pubsub_push" {
  project      = var.project_id
  account_id   = "pubsub-orderbridge-push"
  display_name = "Pub/Sub authenticated push identity for OrderBridge"
}

data "google_project" "current" {
  project_id = var.project_id
}

resource "terraform_data" "deployment_guard" {
  input = var.project_id
  lifecycle {
    precondition {
      condition     = var.confirm_billable_resources
      error_message = "Set confirm_billable_resources=true only after reviewing current GCP pricing and confirming the disposable project has billing and budget controls."
    }
    precondition {
      condition     = !var.enable_pubsub_publisher || (var.enable_orderbridge_subscriber && var.deploy_service)
      error_message = "Enable the OrderBridge subscriber and AegisRev Cloud Run service before enabling the outbox publisher."
    }
    precondition {
      condition     = !var.enable_orderbridge_subscriber || (var.deploy_service && length(trimspace(var.orderbridge_image)) > 0)
      error_message = "OrderBridge push delivery requires both Cloud Run services and a configured orderbridge_image."
    }
  }
}

resource "google_project_iam_member" "sql_client" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.run.email}"
}

resource "google_project_iam_member" "orderbridge_sql_client" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.orderbridge_run.email}"
}

resource "google_pubsub_topic_iam_member" "outbox_publisher" {
  count   = var.enable_pubsub_publisher ? 1 : 0
  project = var.project_id
  topic   = google_pubsub_topic.accepted_orders.name
  role    = "roles/pubsub.publisher"
  member  = "serviceAccount:${google_service_account.run.email}"
}

resource "google_pubsub_topic_iam_member" "dead_letter_publisher" {
  project = var.project_id
  topic   = google_pubsub_topic.accepted_orders_dead_letter.name
  role    = "roles/pubsub.publisher"
  member  = "serviceAccount:service-${data.google_project.current.number}@gcp-sa-pubsub.iam.gserviceaccount.com"
}

resource "google_service_account_iam_member" "pubsub_token_creator" {
  service_account_id = google_service_account.pubsub_push.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:service-${data.google_project.current.number}@gcp-sa-pubsub.iam.gserviceaccount.com"
}

resource "google_secret_manager_secret_iam_member" "db_password_access" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.db_password.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.run.email}"
}

resource "google_secret_manager_secret_iam_member" "webhook_secret_access" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.webhook_secret.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.run.email}"
}

resource "google_secret_manager_secret_iam_member" "status_api_token_access" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.status_api_token.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.run.email}"
}

resource "google_secret_manager_secret_iam_member" "orderbridge_db_password_access" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.orderbridge_db_password.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.orderbridge_run.email}"
}

resource "google_cloud_run_v2_service" "api" {
  count               = var.deploy_service ? 1 : 0
  project             = var.project_id
  name                = var.service_name
  location            = var.region
  deletion_protection = false
  ingress             = "INGRESS_TRAFFIC_ALL"
  labels              = local.labels

  template {
    service_account                  = google_service_account.run.email
    max_instance_request_concurrency = 40
    vpc_access {
      egress = "PRIVATE_RANGES_ONLY"
      network_interfaces {
        network    = google_compute_network.app.id
        subnetwork = google_compute_subnetwork.run.id
      }
    }
    scaling {
      max_instance_count = 3
    }
    volumes {
      name = "cloudsql"
      cloud_sql_instance {
        instances = [google_sql_database_instance.postgres.connection_name]
      }
    }
    containers {
      image = var.image
      ports {
        container_port = 8080
      }
      env {
        name  = "PORT"
        value = "8080"
      }
      env {
        name  = "PGHOST"
        value = "/cloudsql/${google_sql_database_instance.postgres.connection_name}"
      }
      env {
        name  = "PGDATABASE"
        value = var.db_name
      }
      env {
        name  = "PGUSER"
        value = var.db_user
      }
      env {
        name  = "OUTBOX_PUBLISHER_ENABLED"
        value = tostring(var.enable_pubsub_publisher)
      }
      env {
        name  = "PUBSUB_TOPIC"
        value = google_pubsub_topic.accepted_orders.name
      }
      env {
        name = "PGPASSWORD"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.db_password.secret_id
            version = "latest"
          }
        }
      }
      env {
        name = "WEBHOOK_SECRET"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.webhook_secret.secret_id
            version = "latest"
          }
        }
      }
      env {
        name = "STATUS_API_TOKEN"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.status_api_token.secret_id
            version = "latest"
          }
        }
      }
      volume_mounts {
        name       = "cloudsql"
        mount_path = "/cloudsql"
      }
      resources {
        limits   = { cpu = "1", memory = "512Mi" }
        cpu_idle = true
      }
    }
  }
  depends_on = [
    terraform_data.deployment_guard,
    google_project_iam_member.sql_client,
    google_secret_manager_secret_iam_member.db_password_access,
    google_secret_manager_secret_iam_member.webhook_secret_access,
    google_secret_manager_secret_iam_member.status_api_token_access,
    google_pubsub_topic_iam_member.outbox_publisher,
  ]
}

resource "google_cloud_run_v2_service" "orderbridge" {
  count               = var.enable_orderbridge_subscriber ? 1 : 0
  project             = var.project_id
  name                = var.orderbridge_service_name
  location            = var.region
  deletion_protection = false
  ingress             = "INGRESS_TRAFFIC_INTERNAL_ONLY"
  labels              = merge(local.labels, { app = "orderbridge" })

  template {
    service_account                  = google_service_account.orderbridge_run.email
    max_instance_request_concurrency = 20
    vpc_access {
      egress = "PRIVATE_RANGES_ONLY"
      network_interfaces {
        network    = google_compute_network.app.id
        subnetwork = google_compute_subnetwork.run.id
      }
    }
    scaling {
      max_instance_count = 3
    }
    volumes {
      name = "cloudsql"
      cloud_sql_instance {
        instances = [google_sql_database_instance.postgres.connection_name]
      }
    }
    containers {
      image = var.orderbridge_image
      ports {
        container_port = 8080
      }
      env {
        name  = "PORT"
        value = "8080"
      }
      env {
        name  = "PGHOST"
        value = "/cloudsql/${google_sql_database_instance.postgres.connection_name}"
      }
      env {
        name  = "PGDATABASE"
        value = google_sql_database.orderbridge.name
      }
      env {
        name  = "PGUSER"
        value = var.orderbridge_db_user
      }
      env {
        name = "PGPASSWORD"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.orderbridge_db_password.secret_id
            version = "latest"
          }
        }
      }
      env {
        name  = "PUBSUB_PUSH_AUDIENCE"
        value = google_cloud_run_v2_service.orderbridge[0].uri
      }
      volume_mounts {
        name       = "cloudsql"
        mount_path = "/cloudsql"
      }
      resources {
        limits   = { cpu = "1", memory = "512Mi" }
        cpu_idle = true
      }
    }
  }
  depends_on = [
    terraform_data.deployment_guard,
    google_project_iam_member.orderbridge_sql_client,
    google_secret_manager_secret_iam_member.orderbridge_db_password_access,
  ]
}

resource "google_cloud_run_v2_service_iam_member" "pubsub_orderbridge_invoker" {
  count    = var.enable_orderbridge_subscriber ? 1 : 0
  project  = var.project_id
  location = google_cloud_run_v2_service.orderbridge[0].location
  name     = google_cloud_run_v2_service.orderbridge[0].name
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.pubsub_push.email}"
}

resource "google_pubsub_subscription" "accepted_orders_push" {
  count                      = var.enable_orderbridge_subscriber ? 1 : 0
  project                    = var.project_id
  name                       = "aegisrev-order-accepted-orderbridge"
  topic                      = google_pubsub_topic.accepted_orders.name
  ack_deadline_seconds       = 30
  message_retention_duration = "604800s"
  labels                     = merge(local.labels, { app = "orderbridge" })

  push_config {
    push_endpoint = "${google_cloud_run_v2_service.orderbridge[0].uri}/internal/pubsub/order-accepted"
    oidc_token {
      service_account_email = google_service_account.pubsub_push.email
      audience              = google_cloud_run_v2_service.orderbridge[0].uri
    }
  }
  dead_letter_policy {
    dead_letter_topic     = google_pubsub_topic.accepted_orders_dead_letter.id
    max_delivery_attempts = 10
  }
  retry_policy {
    minimum_backoff = "10s"
    maximum_backoff = "600s"
  }
  expiration_policy {
    ttl = "2678400s"
  }
  depends_on = [
    google_cloud_run_v2_service_iam_member.pubsub_orderbridge_invoker,
    google_service_account_iam_member.pubsub_token_creator,
    google_pubsub_topic_iam_member.dead_letter_publisher,
  ]
}

resource "google_pubsub_subscription_iam_member" "dead_letter_subscriber" {
  count        = var.enable_orderbridge_subscriber ? 1 : 0
  project      = var.project_id
  subscription = google_pubsub_subscription.accepted_orders_push[0].name
  role         = "roles/pubsub.subscriber"
  member       = "serviceAccount:service-${data.google_project.current.number}@gcp-sa-pubsub.iam.gserviceaccount.com"
}

resource "google_cloud_run_v2_service_iam_member" "public_webhook" {
  count    = var.deploy_service && var.allow_unauthenticated ? 1 : 0
  project  = var.project_id
  location = google_cloud_run_v2_service.api[0].location
  name     = google_cloud_run_v2_service.api[0].name
  role     = "roles/run.invoker"
  member   = "allUsers"
}
