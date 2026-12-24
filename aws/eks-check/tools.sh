#!/usr/bin/env bash
# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# Installs the EKS check's tools into the run's own folder, each at a pinned
# version whose SHA-256 is checked before it is used, and puts that folder on
# the job's PATH. With --substrate, also clones Agent Substrate at the pinned
# release and checks its commit.
set -euo pipefail
# shellcheck source=aws/eks-check/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

eksctl_version=v0.234.0
eksctl_sha256=d79a3fb8f60031685b685718d4fcf7ca11cc55f1eb35e441c95a8f4c57c8dae2
crane_version=v0.22.1
crane_sha256=0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0
kubectl_version=v1.37.4
kubectl_sha256=dbb78632a3ce9f64c5dbe98bf4200d3063ef67f806745cdf95caf0e1497f4ca8
kubectl_ate_sha256=4e0ae7354d34a58bc094b7d9eb640f759d34300cbc23ee5cdbe3f9e7e06ab35b
tenir_version=0.9.0
tenir_sha256=3fc79d4106abe5e5528368a9bc047acc03ebf576e2820b5a305644e4ebebecb5

# fetch <url> <sha256> <file>: downloads, and keeps the file only if it
# matches.
fetch() {
  curl --fail --silent --show-error --location --proto '=https' --retry 3 --max-time 300 -o "$3" "$1"
  if ! echo "$2  $3" | sha256sum --check --strict --quiet; then
    rm -f "$3"
    die "$1 does not match its pinned SHA-256"
  fi
}

downloads=${work}/downloads
mkdir -p "${downloads}"
github=https://github.com

fetch "${github}/eksctl-io/eksctl/releases/download/${eksctl_version}/eksctl_Linux_amd64.tar.gz" \
  "${eksctl_sha256}" "${downloads}/eksctl.tar.gz"
tar -xzf "${downloads}/eksctl.tar.gz" -C "${bin}" eksctl

fetch "${github}/google/go-containerregistry/releases/download/${crane_version}/go-containerregistry_Linux_x86_64.tar.gz" \
  "${crane_sha256}" "${downloads}/crane.tar.gz"
tar -xzf "${downloads}/crane.tar.gz" -C "${bin}" crane

fetch "https://dl.k8s.io/release/${kubectl_version}/bin/linux/amd64/kubectl" "${kubectl_sha256}" "${bin}/kubectl"
fetch "${github}/agent-substrate/substrate/releases/download/${substrate_tag}/kubectl-ate-linux-amd64" \
  "${kubectl_ate_sha256}" "${bin}/kubectl-ate"

# Tenir's released binary, for its preflight, from where its install line
# takes it.
fetch "https://dl.tenir.dev/v${tenir_version}/tenir-${tenir_version}-linux-amd64.tar.gz" \
  "${tenir_sha256}" "${downloads}/tenir.tar.gz"
tar -xzf "${downloads}/tenir.tar.gz" -C "${bin}" tenir
chmod 755 "${bin}"/*

if [[ -n ${GITHUB_PATH:-} ]]; then
  echo "${bin}" >>"${GITHUB_PATH}"
fi
# What each says of itself: the checksums above are what pins them.
for tool in "eksctl version" "crane version" "kubectl version --client" "kubectl-ate --version" \
  "tenir --version" "aws --version"; do
  echo "${tool%% *}: $(${tool} 2>&1 | tr '\n' ' ' || true)"
done | tee "${out}/tools.txt"

if [[ ${1:-} == --substrate ]]; then
  rm -rf "${checkout}"
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "${substrate_tag}" \
    https://github.com/agent-substrate/substrate.git "${checkout}"
  commit=$(git -C "${checkout}" rev-parse HEAD)
  [[ ${commit} == "${substrate_commit}" ]] ||
    die "Agent Substrate ${substrate_tag} is at ${commit}, not the pinned ${substrate_commit}"
  echo "Agent Substrate ${substrate_tag} at ${commit}" | tee -a "${out}/tools.txt"
fi
