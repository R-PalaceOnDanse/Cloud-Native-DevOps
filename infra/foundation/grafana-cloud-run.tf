# Grafana on Cloud Run behind Identity-Aware Proxy (ADR-0023): an HTTPS address that only the Google
# accounts admitted by the access stack (monitoring_access.tf) get through. No disk: the datasource
# and the dashboards are files, mounted from Secret Manager.

locals {
  # Created by the access stack (infra/access/grafana_secret.tf); the value is added by hand.
  grafana_secret_name = "grafana-admin-password"

  grafana_version = "13.3.0"
  grafana_service = "grafana"
  # The deterministic run.app address, known before the service exists: Grafana needs it to start.
  grafana_url = "https://${local.grafana_service}-${data.google_project.this.number}.${var.region}.run.app"
  # The audience of the token IAP signs for this service.
  grafana_iap_audience = "/projects/${data.google_project.this.number}/locations/${var.region}/services/${local.grafana_service}"
  iap_service_agent    = "serviceAccount:service-${data.google_project.this.number}@gcp-sa-iap.iam.gserviceaccount.com"

  # One secret per file, as Cloud Run mounts one secret per directory. None of them is confidential:
  # Secret Manager is only the way to put a file in the container without building an image.
  grafana_files = {
    datasources = {
      directory = "/etc/grafana/provisioning/datasources"
      file      = "datasources.yaml"
      content = yamlencode({
        apiVersion = 1
        datasources = [{
          uid       = "gcm" # the dashboards point to it
          name      = "Google Cloud Monitoring"
          type      = "stackdriver"
          access    = "proxy"
          isDefault = true
          jsonData = {
            authenticationType = "gce"
            defaultProject     = var.project_id
          }
        }]
      })
    }
    dashboard-provider = {
      directory = "/etc/grafana/provisioning/dashboards"
      file      = "dashboardproviders.yaml"
      content = yamlencode({
        apiVersion = 1
        providers = [{
          name            = "default"
          orgId           = 1
          type            = "file"
          disableDeletion = true
          options         = { path = "/etc/grafana/dashboards" }
        }]
      })
    }
    dashboard-cluster = {
      directory = "/etc/grafana/dashboards/cluster"
      file      = "cluster.json"
      content   = replace(file("dashboards/cluster.json"), "__PROJECT_ID__", var.project_id)
    }
    dashboard-serverless = {
      directory = "/etc/grafana/dashboards/serverless"
      file      = "serverless.json"
      content   = replace(file("dashboards/serverless.json"), "__PROJECT_ID__", var.project_id)
    }
  }

  grafana_env = {
    GF_SERVER_ROOT_URL = local.grafana_url
    # IAP has already authenticated the visitor: Grafana checks the signature, the issuer and the
    # audience of its token, and creates the user, as a Viewer.
    GF_AUTH_JWT_ENABLED                   = "true"
    GF_AUTH_JWT_HEADER_NAME               = "X-Goog-IAP-JWT-Assertion"
    GF_AUTH_JWT_JWK_SET_URL               = "https://www.gstatic.com/iap/verify/public_key-jwk"
    GF_AUTH_JWT_EXPECT_CLAIMS             = jsonencode({ iss = "https://cloud.google.com/iap", aud = local.grafana_iap_audience })
    GF_AUTH_JWT_USERNAME_CLAIM            = "email"
    GF_AUTH_JWT_EMAIL_CLAIM               = "email"
    GF_AUTH_JWT_AUTO_SIGN_UP              = "true"
    GF_USERS_AUTO_ASSIGN_ORG_ROLE         = "Viewer"
    GF_USERS_ALLOW_SIGN_UP                = "false"
    GF_ANALYTICS_REPORTING_ENABLED        = "false"
    GF_ANALYTICS_CHECK_FOR_UPDATES        = "false"
    GF_SECURITY_ADMIN_USER                = "admin"
    GF_ANALYTICS_CHECK_FOR_PLUGIN_UPDATES = "false"
  }
}

# Cloud Run pulls the official image through this cache of Docker Hub.
resource "google_artifact_registry_repository" "dockerhub" {
  project       = var.project_id
  location      = var.region
  repository_id = "dockerhub"
  description   = "Remote repository: cache of the Docker Hub images run on Cloud Run."
  format        = "DOCKER"
  mode          = "REMOTE_REPOSITORY"

  remote_repository_config {
    docker_repository {
      public_repository = "DOCKER_HUB"
    }
  }

  depends_on = [google_project_service.artifactregistry]
}

# Grafana's own identity: it reads metrics and its files, nothing else.
resource "google_service_account" "grafana" {
  project      = var.project_id
  account_id   = "grafana-run"
  display_name = "Grafana on Cloud Run"
}

resource "google_project_iam_member" "grafana_run_monitoring_viewer" {
  project = var.project_id
  role    = "roles/monitoring.viewer"
  member  = google_service_account.grafana.member
}

resource "google_secret_manager_secret_iam_member" "grafana_run_reads_admin" {
  secret_id = "projects/${var.project_id}/secrets/${local.grafana_secret_name}"
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.grafana.member

  depends_on = [google_project_service.secretmanager]
}

resource "google_secret_manager_secret" "grafana_file" {
  for_each  = local.grafana_files
  project   = var.project_id
  secret_id = "grafana-file-${each.key}"

  replication {
    auto {}
  }

  depends_on = [google_project_service.secretmanager]
}

resource "google_secret_manager_secret_version" "grafana_file" {
  for_each    = local.grafana_files
  secret      = google_secret_manager_secret.grafana_file[each.key].id
  secret_data = each.value.content

  # A changed file makes a new version, and with it a new revision of the service.
  lifecycle {
    create_before_destroy = true
  }
}

resource "google_secret_manager_secret_iam_member" "grafana_run_reads_file" {
  for_each  = local.grafana_files
  secret_id = google_secret_manager_secret.grafana_file[each.key].id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.grafana.member
}

# Terraform reads a version back to refresh it, in a plan too. The plan account may read these files,
# which are all in the repository: it gets no other secret.
resource "google_secret_manager_secret_iam_member" "plan_reads_grafana_file" {
  for_each  = local.grafana_files
  secret_id = google_secret_manager_secret.grafana_file[each.key].id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:github-plan@${var.project_id}.iam.gserviceaccount.com"
}

resource "google_cloud_run_v2_service" "grafana" {
  project             = var.project_id
  location            = var.region
  name                = local.grafana_service
  ingress             = "INGRESS_TRAFFIC_ALL"
  iap_enabled         = true
  deletion_protection = false

  template {
    service_account = google_service_account.grafana.email

    # Nothing runs when nobody looks. One instance at most: its local database is not shared.
    scaling {
      min_instance_count = 0
      max_instance_count = 1
    }

    containers {
      image = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.dockerhub.repository_id}/grafana/grafana:${local.grafana_version}"

      ports {
        container_port = 3000
      }

      resources {
        limits = {
          cpu    = "1"
          memory = "1Gi"
        }
        cpu_idle          = true
        startup_cpu_boost = true
      }

      startup_probe {
        period_seconds    = 5
        timeout_seconds   = 3
        failure_threshold = 36 # three minutes: the first start builds the database

        http_get {
          path = "/api/health"
        }
      }

      dynamic "env" {
        for_each = local.grafana_env
        content {
          name  = env.key
          value = env.value
        }
      }

      # The password of the admin account, created by the access stack; its value is added by hand.
      env {
        name = "GF_SECURITY_ADMIN_PASSWORD"
        value_source {
          secret_key_ref {
            secret  = local.grafana_secret_name
            version = "latest"
          }
        }
      }

      dynamic "volume_mounts" {
        for_each = local.grafana_files
        content {
          name       = volume_mounts.key
          mount_path = volume_mounts.value.directory
        }
      }
    }

    dynamic "volumes" {
      for_each = local.grafana_files
      content {
        name = volumes.key
        secret {
          secret = google_secret_manager_secret.grafana_file[volumes.key].secret_id
          items {
            version = google_secret_manager_secret_version.grafana_file[volumes.key].version
            path    = volumes.value.file
          }
        }
      }
    }
  }

  depends_on = [
    google_project_service.run,
    google_project_service.iap,
    google_project_iam_member.grafana_run_monitoring_viewer,
    google_secret_manager_secret_iam_member.grafana_run_reads_admin,
    google_secret_manager_secret_iam_member.grafana_run_reads_file,
  ]
}

# The only invoker: IAP. Nobody calls the service without passing it, and there is no allUsers.
resource "google_cloud_run_v2_service_iam_member" "grafana_iap_invoker" {
  project  = var.project_id
  location = var.region
  name     = google_cloud_run_v2_service.grafana.name
  role     = "roles/run.invoker"
  member   = local.iap_service_agent
}
