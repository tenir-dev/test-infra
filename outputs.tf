# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0

# deploy.sh turns these into the files under out/.

output "cluster" {
  value = {
    name     = google_container_cluster.this.name
    endpoint = "https://${google_container_cluster.this.endpoint}"
    ca       = google_container_cluster.this.master_auth[0].cluster_ca_certificate
    context  = "gke_${var.project}_${var.zone}_${google_container_cluster.this.name}"
  }
}

output "registry" {
  value = "${var.region}-docker.pkg.dev/${var.project}/${google_artifact_registry_repository.this.repository_id}"
}

# Docker configurations: the user is _json_key, the password the key's JSON.
output "docker_config" {
  sensitive = true
  value = {
    for who, key in google_service_account_key.registry : who => jsonencode({
      auths = {
        "${var.region}-docker.pkg.dev" = {
          auth = base64encode("_json_key:${jsonencode(jsondecode(base64decode(key.private_key)))}")
        }
      }
    })
  }
}

output "bucket" {
  value = { name = google_storage_bucket.snapshots.name, region = var.region }
}

output "bucket_keys" {
  sensitive = true
  value     = { id = google_storage_hmac_key.snapshots.access_id, secret = google_storage_hmac_key.snapshots.secret }
}
