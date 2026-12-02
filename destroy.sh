#!/usr/bin/env bash
# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# Removes everything that deploy.sh made from this checkout, the disks that
# the test's volumes left, and the files under out/. See README.md. Run
# again, it goes on from where it stopped, and with nothing left it only says
# so.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

yes=""
while (($# > 0)); do
  case "$1" in
  --yes) yes=1; shift ;;
  -h | --help) echo "usage: ./destroy.sh [--yes]"; exit 0 ;;
  *) die "unknown argument $1; usage: ./destroy.sh [--yes]" ;;
  esac
done
cd "${root}"
# No state: no apply ever began here.
if [[ ! -s ${state}/terraform.tfstate ]]; then
  rm -rf "${out}" "${state}"
  echo "nothing to destroy: this checkout holds no run"
  exit 0
fi
[[ -s ${vars} ]] || die "there is a state, but not ${vars}, which names its project: put it back"
need tofu jq curl
project=$(jq -er .project "${vars}")
zone=$(jq -er .zone "${vars}")
run=$(jq -er .run "${vars}")

tofu init -input=false >/dev/null
echo "Run ${run} in the project ${project}:"
tofu state list 2>/dev/null | sed 's/^/  /' || true
confirm "Remove all of it, and the disks and the files of the run? It cannot be undone."
tofu destroy -auto-approve -input=false -var-file="${vars}"

# The disks of the test's volumes: GKE leaves them when a cluster goes. They
# carry the run's label, which the default StorageClass of deploy.sh sets.
disks=https://compute.googleapis.com/compute/v1/projects/${project}/zones/${zone}/disks
api() {
  local token
  token=$("${plugin}" --use_application_default_credentials | jq -er .status.token)
  # The token on standard input, so that no process list shows it.
  printf 'header = "Authorization: Bearer %s"\nheader = "x-goog-user-project: %s"\n' "${token}" "${project}" |
    curl -sSf -K - "$@"
}
left=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
  found=$(api -G --data-urlencode "filter=labels.tenir-run=${run}" "${disks}")
  left=$(jq -r '.items[]?.name' <<<"${found}")
  [[ -n ${left} ]] || break
  for disk in ${left}; do
    echo "removing the disk ${disk}"
    api -X DELETE "${disks}/${disk}" >/dev/null || echo "  not yet"
  done
  sleep 10
done
[[ -z ${left} ]] || die "these disks are still there: ${left//$'\n'/ }. Run destroy.sh again"

rm -rf "${out}" "${state}"
echo "run ${run} is gone"
