# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0

locals {
  name   = "tenir-test-${var.run}"
  labels = { purpose = "tenir-test", ephemeral = "true", tenir-run = var.run }

  # Agent Substrate's atelet runs the node's image credential plugin inside
  # its own pod, so it signs in as this principal and not as the node.
  atelet = "principal://iam.googleapis.com/projects/${data.google_project.this.number}/locations/global/workloadIdentityPools/${var.project}.svc.id.goog/subject/ns/ate-system/sa/atelet"
}

# The APIs. They stay on after destroy: something else may use them.
resource "google_project_service" "api" {
  for_each = toset([
    "artifactregistry.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "compute.googleapis.com",
    "container.googleapis.com",
    "iam.googleapis.com",
    "storage.googleapis.com",
  ])

  service            = each.key
  disable_on_destroy = false
}

data "google_project" "this" {
  depends_on = [google_project_service.api]
}

# The network.

resource "google_compute_network" "this" {
  name                    = local.name
  auto_create_subnetworks = false

  depends_on = [google_project_service.api]
}

resource "google_compute_subnetwork" "this" {
  name                     = local.name
  network                  = google_compute_network.this.id
  ip_cidr_range            = "10.10.0.0/20"
  private_ip_google_access = true
}

# The cluster.

resource "google_service_account" "node" {
  account_id   = "${local.name}-node"
  display_name = "Nodes of ${local.name}"

  depends_on = [google_project_service.api]
}

resource "google_project_iam_member" "node" {
  project = var.project
  role    = "roles/container.defaultNodeServiceAccount"
  member  = google_service_account.node.member
}

resource "google_container_cluster" "this" {
  name     = local.name
  location = var.zone

  network    = google_compute_network.this.id
  subnetwork = google_compute_subnetwork.this.id
  ip_allocation_policy {}

  release_channel {
    channel = var.release_channel
  }
  min_master_version = var.kubernetes_version

  # Agent Substrate issues its pods' certificates through these. The setup
  # that Google's team keeps for it on GKE turns them on too.
  enable_k8s_beta_apis {
    enabled_apis = [
      "certificates.k8s.io/v1beta1/clustertrustbundles",
      "certificates.k8s.io/v1beta1/podcertificaterequests",
    ]
  }

  # AX's server is guarded by a network policy alone: Dataplane V2 enforces it.
  datapath_provider = "ADVANCED_DATAPATH"

  workload_identity_config {
    workload_pool = "${var.project}.svc.id.goog"
  }

  # Off, to leave the nodes' room to the test.
  logging_service    = "none"
  monitoring_service = "none"

  initial_node_count = var.node_count
  node_config {
    machine_type    = var.machine_type
    spot            = var.spot
    image_type      = "COS_CONTAINERD"
    disk_type       = "pd-balanced"
    disk_size_gb    = 100
    service_account = google_service_account.node.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
    resource_labels = local.labels

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    linux_node_config {
      # More than Container-Optimized OS's 128 and 8192, for the sandboxes.
      sysctls = {
        "fs.inotify.max_user_instances" = "65536"
        "fs.inotify.max_user_watches"   = "1048576"
      }
    }
  }

  resource_labels     = local.labels
  deletion_protection = false

  depends_on = [google_project_iam_member.node]
}

# The registry, and who may read it and push to it.

resource "google_artifact_registry_repository" "this" {
  repository_id = local.name
  location      = var.region
  format        = "DOCKER"
  labels        = local.labels

  depends_on = [google_project_service.api]
}

resource "google_service_account" "registry" {
  for_each = { push = "Pushes to", read = "Reads" }

  account_id   = "${local.name}-${each.key}"
  display_name = "${each.value} the registry ${local.name}"

  depends_on = [google_project_service.api]
}

resource "google_service_account_key" "registry" {
  for_each = google_service_account.registry

  service_account_id = each.value.name
}

resource "google_artifact_registry_repository_iam_member" "this" {
  for_each = {
    push   = { role = "roles/artifactregistry.writer", member = google_service_account.registry["push"].member }
    read   = { role = "roles/artifactregistry.reader", member = google_service_account.registry["read"].member }
    node   = { role = "roles/artifactregistry.reader", member = google_service_account.node.member }
    atelet = { role = "roles/artifactregistry.reader", member = local.atelet }
  }

  location   = google_artifact_registry_repository.this.location
  repository = google_artifact_registry_repository.this.name
  role       = each.value.role
  member     = each.value.member

  # The project's workload identity pool comes with its first cluster.
  depends_on = [google_container_cluster.this]
}

# The bucket of the snapshots, and its keys for the S3-compatible API.

resource "google_storage_bucket" "snapshots" {
  name                        = "${local.name}-snapshots"
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = true
  labels                      = local.labels

  # Keep nothing, and bill nothing, once an object is deleted.
  soft_delete_policy {
    retention_duration_seconds = 0
  }

  depends_on = [google_project_service.api]
}

resource "google_service_account" "snapshots" {
  account_id   = "${local.name}-snap"
  display_name = "Writes the bucket ${local.name}-snapshots"

  depends_on = [google_project_service.api]
}

resource "google_storage_bucket_iam_member" "snapshots" {
  # The second role lets Tenir's preflight ask whether the bucket exists.
  for_each = toset(["roles/storage.objectAdmin", "roles/storage.legacyBucketReader"])

  bucket = google_storage_bucket.snapshots.name
  role   = each.key
  member = google_service_account.snapshots.member
}

resource "google_storage_hmac_key" "snapshots" {
  service_account_email = google_service_account.snapshots.email
}
