# Who may open the monitoring in a browser (ADR-0023). Identity-Aware Proxy (IAP) stands in front of
# Grafana; the Cloud Monitoring, Logging and Trace pages of the console use the project roles of
# members.tf, which the same people already have.

locals {
  monitoring_users = setunion(var.team_members, [var.instructor_email])
}

# Passing IAP needs this role: neither Owner nor Editor includes it.
resource "google_project_iam_member" "monitoring_iap_user" {
  for_each = local.monitoring_users

  project = var.project_id
  role    = "roles/iap.httpsResourceAccessor"
  member  = "user:${each.value}"

  depends_on = [google_project_service.required]
}

# The account IAP calls Cloud Run with. It is created here, by an Owner, so that the foundation stack
# can give it roles/run.invoker on the Grafana service without any new right for github-apply.
resource "google_project_service_identity" "iap" {
  provider = google-beta

  project = var.project_id
  service = "iap.googleapis.com"

  depends_on = [google_project_service.required]
}
