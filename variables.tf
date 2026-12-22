# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0

# deploy.sh sets the first four.

variable "project" {
  description = "The GCP project's id."
  type        = string
}

variable "region" {
  description = "The region of the registry, the bucket and the network, such as europe-west1."
  type        = string
}

variable "zone" {
  description = "The cluster's zone, in the region, such as europe-west1-b."
  type        = string

  validation {
    condition     = startswith(var.zone, "${var.region}-")
    error_message = "The zone must be in the region."
  }
}

variable "run" {
  description = "The run's suffix, six hexadecimal characters, in every name."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{6}$", var.run))
    error_message = "The run must be six hexadecimal characters."
  }
}

variable "release_channel" {
  description = "GKE's release channel. Agent Substrate needs 1.37 on GKE, which on 2026-12-09 only RAPID offers."
  type        = string
  default     = "RAPID"
}

variable "kubernetes_version" {
  description = "The GKE version. GKE retires versions: when it refuses this one, take a newer 1.37 of the channel."
  type        = string
  default     = "1.37.3-gke.1094000"

  validation {
    condition     = startswith(var.kubernetes_version, "1.37")
    error_message = "Agent Substrate v1.0.0 supports Kubernetes 1.36 and 1.37, and on GKE it needs 1.37."
  }
}

variable "machine_type" {
  description = "The nodes' machine type."
  type        = string
  default     = "e2-standard-8"
}

variable "node_count" {
  description = "How many nodes."
  type        = number
  default     = 1
}

variable "spot" {
  description = "Spot nodes: cheaper, and Google may stop them at any time."
  type        = bool
  default     = false
}
