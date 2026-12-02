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

# The sum of what is free: 7910m less 1.25 CPUs, 29 GiB less 1 GiB and 300 MiB.
nodes='{"items":[{"status":{"allocatable":{"cpu":"7910m","memory":"30408704Ki"}}}]}'
pods='{"items":[
  {"status":{"phase":"Running"},"spec":{"initContainers":[{"restartPolicy":"Always","resources":{"requests":{"cpu":"250m"}}},{"resources":{"requests":{"cpu":"4"}}}],
   "containers":[{"resources":{"requests":{"cpu":"1","memory":"1Gi"}}},{"resources":{}}]}},
  {"status":{"phase":"Pending"},"spec":{"containers":[{"resources":{"requests":{"memory":"300Mi"}}}]}},
  {"status":{"phase":"Succeeded"},"spec":{"containers":[{"resources":{"requests":{"cpu":"9"}}}]}}]}'
got=$(jq -n --slurpfile nodes <(echo "${nodes}") --slurpfile pods <(echo "${pods}") -r -f free.jq)
[[ ${got} == "6660m CPU and 28372 MiB of memory" ]] || fail "free.jq says: ${got}"
echo "every check passed"
