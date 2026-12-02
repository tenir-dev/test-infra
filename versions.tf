# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0

terraform {
  required_version = ">= 1.8.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "8.12.0"
    }
  }

  # The state stays in this checkout, in a folder git ignores.
  backend "local" {
    path = "state/terraform.tfstate"
  }
}

provider "google" {
  project = var.project
  region  = var.region
  zone    = var.zone

  # Your own sign-in has no project of its own: count its calls on this one.
  user_project_override = true
  billing_project       = var.project

  default_labels = local.labels
}
