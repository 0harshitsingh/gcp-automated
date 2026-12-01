terraform {
  required_version = ">= 1.5"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 6.0"
    }
  }
}

provider "google" {
  project = var.project_id
}

locals {
  region = join("-", slice(split("-", var.zone), 0, 2))   # us-east4-a -> us-east4
}

resource "google_container_cluster" "gke" {
  name                = var.cluster_name
  project             = var.project_id
  location            = var.zone
  deletion_protection = false

  network    = "projects/${var.host_project_id}/global/networks/${var.network}"
  subnetwork = "projects/${var.host_project_id}/regions/${local.region}/subnetworks/${var.nodes_subnet}"

  remove_default_node_pool = true
  initial_node_count       = 1

  # The temporary default pool (deleted right after creation) must use the node
  # service account too. Without this, GKE uses the default Compute service
  # account, which gha-gke is not allowed to act as.
  node_config {
    service_account = var.node_sa_email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  ip_allocation_policy {
    cluster_secondary_range_name  = "pods"
    services_secondary_range_name = "services"
  }

  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
    master_ipv4_cidr_block  = var.master_cidr
  }

  resource_labels = {
    environment = var.environment
    managed_by  = "github-actions"
  }
}

resource "google_container_node_pool" "primary" {
  name       = "primary"
  project    = var.project_id
  location   = var.zone
  cluster    = google_container_cluster.gke.name
  node_count = var.node_count

  node_config {
    machine_type    = var.machine_type
    spot            = var.spot
    disk_size_gb    = 50
    disk_type       = "pd-standard"
    service_account = var.node_sa_email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
  }
}

output "cluster_name" {
  value = google_container_cluster.gke.name
}

output "get_credentials" {
  value = "gcloud container clusters get-credentials ${var.cluster_name} --zone ${var.zone} --project ${var.project_id}"
}
