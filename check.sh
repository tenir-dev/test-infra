#!/usr/bin/env bash
# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# Every check that needs no credentials and no GCP: this machine's and the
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
shellcheck -x ./*.sh

# What must never be pushed is ignored.
for path in out/test-inputs.env out/kubeconfig out/registry-push.json out/registry-read.json out/snapshot-keys.env \
  state/terraform.tfstate state/terraform.tfstate.backup state/run.tfvars.json state/deploy.tfplan \
  terraform.tfstate x.tfstate.backup x.tfplan x.tfvars .terraform/providers sa-key.json x.pem x.key kubeconfig; do
  git check-ignore -q "${path}" || fail "${path} is not ignored"
done
for path in main.tf README.md .terraform.lock.hcl deploy.sh; do
  ! git check-ignore -q "${path}" || fail "${path} is ignored"
done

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
