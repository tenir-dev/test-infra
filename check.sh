#!/usr/bin/env bash
# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# Every check that needs no credentials and no cloud: this machine's and the
# workflow's. It calls no cloud.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
fail() {
  echo "check.sh: $1" >&2
  exit 1
}

tofu fmt -check -diff
tofu init -backend=false -input=false >/dev/null
tofu validate
shellcheck -x ./*.sh aws/eks-check/*.sh

# What must never be pushed is ignored.
for path in out/test-inputs.env out/kubeconfig out/registry-push.json out/registry-read.json out/snapshot-keys.env \
  state/terraform.tfstate state/terraform.tfstate.backup state/run.tfvars.json state/deploy.tfplan \
  terraform.tfstate x.tfstate.backup x.tfplan x.tfvars .terraform/providers sa-key.json x.pem x.key kubeconfig; do
  git check-ignore -q "${path}" || fail "${path} is not ignored"
done
for path in main.tf README.md .terraform.lock.hcl deploy.sh aws/eks-check/cluster.yaml aws/eks-check/role.yaml \
  aws/eks-check/up.sh .github/workflows/eks-check.yml; do
  ! git check-ignore -q "${path}" || fail "${path} is ignored"
done
git check-ignore -q out/eks-check/summary.md || fail "out/eks-check/ is not ignored"

# The EKS check: its rule for the kernel, its manifest changes refusing files
# they do not expect, and its eksctl config with every value filled in.
(
  export EKS_CHECK_LINT=1
  # shellcheck source=aws/eks-check/lib.sh
  source aws/eks-check/lib.sh
  for release in 6.6.23 6.7.0 6.12.58-82.121.amzn2023.x86_64 7.0.1; do
    kernel_meets "${release}" || fail "kernel_meets refuses ${release}"
  done
  for release in 6.6.22 6.6 6.1.158-180.294.amzn2023.x86_64 5.15.0 unknown; do
    ! kernel_meets "${release}" || fail "kernel_meets accepts ${release}"
  done
  tmp=$(mktemp -d)
  trap 'rm -rf "${tmp}"' EXIT
  mkdir -p "${tmp}/base"
  printf '        - name: ATE_STORAGE_BACKEND\n          value: "gcs"\n' >"${tmp}/ate-api-server.yaml"
  printf '%s\n' '          path: /home/kubernetes/bin' '          type: DirectoryOrCreate' \
    '          path: /etc/srv/kubernetes/cri_auth_config.yaml' '          type: FileOrCreate' \
    '        - name: ATE_STORAGE_BACKEND' '          value: "gcs"' >"${tmp}/atelet.yaml"
  printf '  - ../atelet.yaml\n  - ../atenet-router-monitoring.yaml\n' >"${tmp}/base/kustomization.yaml"
  adapt_manifests "${tmp}" eu-west-1 || fail "adapt_manifests refuses manifests in the shape of ${substrate_tag}"
  [[ $(cat "${tmp}/ate-api-server.yaml") == $'        - name: ATE_STORAGE_BACKEND\n          value: "s3"\n        - name: AWS_REGION\n          value: "eu-west-1"' ]] ||
    fail "adapt_manifests wrote: $(cat "${tmp}/ate-api-server.yaml")"
  grep -qx '          path: /etc/eks/image-credential-provider/config.json' "${tmp}/atelet.yaml" ||
    fail "adapt_manifests left atelet on GKE's credential provider"
  ! adapt_manifests "${tmp}" eu-west-1 2>/dev/null || fail "adapt_manifests changes manifests twice"
  region=eu-west-1 account=123456789012 partition=aws
  render aws/eks-check/cluster.yaml "${tmp}/cluster.yaml"
  if command -v yamllint >/dev/null; then
    rules='line-length: {max: 160}, document-start: disable, truthy: {check-keys: false}, comments: {min-spaces-from-content: 1}'
    yamllint -s -d "{extends: default, rules: {${rules}}}" \
      aws/eks-check/cluster.yaml "${tmp}/cluster.yaml" .github/workflows/eks-check.yml
  else
    echo "yamllint is not installed: the EKS check's YAML is not linted"
  fi
)
if command -v actionlint >/dev/null; then
  actionlint
else
  echo "actionlint is not installed: the workflows are not linted"
fi

# No tracked file holds a key.
! git grep -nE -e '-----BEGIN [A-Z ]*PRIVATE KEY|"private_key": *"|AWS_SECRET_ACCESS_KEY=[A-Za-z0-9/+]{20}|ghp_[A-Za-z0-9]{20}|github_pat_[A-Za-z0-9_]{20}' || fail "a key is tracked"

# What is free on one node: 7910m less 1.25 CPUs, 29 GiB less 1 GiB and 300 MiB.
free() { jq -n --slurpfile nodes <(echo "$1") --slurpfile pods <(echo "$2") -r -f free.jq; }
nodes='{"items":[{"metadata":{"name":"a"},"status":{"allocatable":{"cpu":"7910m","memory":"30408704Ki"}}}]}'
pods='{"items":[
  {"status":{"phase":"Running"},"spec":{"nodeName":"a","initContainers":[{"restartPolicy":"Always","resources":{"requests":{"cpu":"250m"}}},{"resources":{"requests":{"cpu":"4"}}}],
   "containers":[{"resources":{"requests":{"cpu":"1","memory":"1Gi"}}},{"resources":{}}]}},
  {"status":{"phase":"Pending"},"spec":{"nodeName":"a","containers":[{"resources":{"requests":{"memory":"300Mi"}}}]}},
  {"status":{"phase":"Succeeded"},"spec":{"nodeName":"a","containers":[{"resources":{"requests":{"cpu":"9"}}}]}}]}'
got=$(free "${nodes}" "${pods}")
want="  a: 6660m CPU and 28372 MiB of memory
  In total, on 1 node: 6660m CPU and 28372 MiB of memory"
[[ ${got} == "${want}" ]] || fail "free.jq says, of one node: ${got}"

# Two nodes, each with less than the database asks, and a pod on no node yet,
# which counts in the total alone.
nodes='{"items":[{"metadata":{"name":"a"},"status":{"allocatable":{"cpu":"3920m","memory":"13Gi"}}},
  {"metadata":{"name":"b"},"status":{"allocatable":{"cpu":"3920m","memory":"13Gi"}}}]}'
pods='{"items":[
  {"status":{"phase":"Running"},"spec":{"nodeName":"a","containers":[{"resources":{"requests":{"cpu":"2","memory":"1Gi"}}}]}},
  {"status":{"phase":"Running"},"spec":{"nodeName":"b","containers":[{"resources":{"requests":{"cpu":"1950m"}}}]}},
  {"status":{"phase":"Pending"},"spec":{"containers":[{"resources":{"requests":{"cpu":"500m","memory":"1Gi"}}}]}}]}'
got=$(free "${nodes}" "${pods}")
want="  a: 1920m CPU and 12288 MiB of memory
  b: 1970m CPU and 13312 MiB of memory
  In total, on 2 nodes: 3390m CPU and 24576 MiB of memory (short) (no node fits the database)"
[[ ${got} == "${want}" ]] || fail "free.jq says, of two nodes: ${got}"
echo "every check passed"
