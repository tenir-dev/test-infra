#!/usr/bin/env bash
# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# Installs Agent Substrate v1.0.1 on the cluster with upstream's own
# installer, ate-setup, from the checkout tools.sh made, and its released
# images. Three of upstream's manifests are changed first where they are
# GKE's (adapt_manifests in lib.sh says how and why), and the change is kept
# as evidence, substrate-changes.diff.
set -euo pipefail
# shellcheck source=aws/eks-check/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
owns 3 4 lifecycle

aws_names
[[ -d ${checkout}/.git ]] || stop "no checkout of Agent Substrate at ${checkout}: run tools.sh --substrate first"
manifests=${checkout}/manifests/ate-install

say "upstream's manifests, changed for EKS"
git -C "${checkout}" checkout --quiet -- manifests
adapt_manifests "${manifests}" "${region}" ||
  stop "upstream's manifests are not as they were in ${substrate_tag}, so the changes for EKS do not apply"
git -C "${checkout}" diff >"${out}/substrate-changes.diff"
git -C "${checkout}" diff --stat

say "ate-setup, built from the checkout"
(cd "${checkout}" && go build -o "${bin}/ate-setup" ./cmd/ate-setup)

# The installer outside kind asks for GCS's transfer account and project on
# every install. Their values only matter on GCS: on S3 the plugin's
# credential exchange answers unimplemented and never uses them. The context
# keeps the installer from asking gcloud for credentials.
say "Agent Substrate ${substrate_tag}, with ate-setup deploy ate-system"
start=$(date +%s)
cd "${checkout}"
if ! record substrate-install.log ate-setup deploy ate-system \
  --kubeconfig "${kubeconfig}" --context "${context}" --no-dev-env \
  --image-repo "${substrate_images}" --image-tag "${substrate_tag}" \
  --sandbox-classes=gvisor \
  --credential-provider='{"name":"k8s.io"}' \
  --ingress-allowed-spiffe-ids=spiffe://cluster.local/ns/ate-system/sa/atenet-client \
  --snapshot-location="s3://${bucket}/" --storage-bucket-name="${bucket}" \
  --snapshot-transfer-gsa-name=not-used-on-s3 --gcp-project-id=not-used-on-s3 \
  --ateapi-postgres-storage-class="${storage_class}" \
  --rollout-timeout=10m --record-dir="${out}/ate-setup-records"; then
  k get pods -A -o wide >"${out}/pods-after-install.txt" 2>&1 || true
  k -n ate-system get events --sort-by=.lastTimestamp >"${out}/ate-system-events.txt" 2>&1 || true
  why=$(grep -m 1 -E '^Error|error:' "${out}/substrate-install.log" || tail -n 1 "${out}/substrate-install.log")
  fact "Agent Substrate install" "failed after $((($(date +%s) - start) / 60)) minutes: ${why}"
  for n in 3 4 lifecycle; do
    answer "${n}" "not measured" "Agent Substrate's install failed: ${why} (substrate-install.log)"
  done
  exit 1
fi
fact "Agent Substrate install" "${substrate_tag} came up in $((($(date +%s) - start) / 60)) minutes with ate-setup, from upstream's manifests with three changes for EKS (substrate-changes.diff)"
k get pods -A -o wide | tee "${out}/pods-after-install.txt"
