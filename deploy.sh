#!/usr/bin/env bash
# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# Makes the test infrastructure on GCP, then writes what the Tenir test needs
# under out/. See README.md. Run again, it changes what is there, and makes
# nothing twice.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
usage="usage: ./deploy.sh [--yes] [--spot] --project <id> --region <region> --zone <zone>
(or PROJECT, REGION and ZONE in the environment)"

project=${PROJECT:-} region=${REGION:-} zone=${ZONE:-} yes="" spot=false
while (($# > 0)); do
  case "$1" in
  --yes) yes=1; shift ;;
  --spot) spot=true; shift ;;
  --project | --region | --zone)
    (($# >= 2)) || die "$1 takes a value
${usage}"
    case "$1" in
    --project) project=$2 ;;
    --region) region=$2 ;;
    --zone) zone=$2 ;;
    esac
    shift 2
    ;;
  -h | --help) echo "${usage}"; exit 0 ;;
  *) die "unknown argument $1
${usage}" ;;
  esac
done
[[ -n ${project} && -n ${region} && -n ${zone} ]] || die "the project, the region and the zone are needed
${usage}"
need tofu jq kubectl
cd "${root}"
mkdir -p "${state}" "${out}"
chmod 700 "${state}" "${out}"

# The run's suffix is made once. The state belongs to one project and place.
if [[ -s ${vars} ]]; then
  run=$(jq -er .run "${vars}")
  jq -e --arg p "${project}" --arg r "${region}" --arg z "${zone}" \
    '.project == $p and .region == $r and .zone == $z' "${vars}" >/dev/null ||
    die "this checkout holds run ${run}, made in another project, region or zone: destroy it first, or use another checkout"
else
  run=$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')
fi
jq -n --arg project "${project}" --arg region "${region}" --arg zone "${zone}" --arg run "${run}" --argjson spot "${spot}" \
  '$ARGS.named' >"${vars}.new"
mv "${vars}.new" "${vars}"

tofu init -input=false
tofu plan -input=false -var-file="${vars}" -out="${state}/deploy.tfplan"
confirm "Run ${run}: make this in the project ${project}? It costs money until ./destroy.sh."
if ! tofu apply -input=false "${state}/deploy.tfplan" 2>&1 | tee "${state}/apply.log"; then
  rm -f "${state}/deploy.tfplan"
  if grep -q disableServiceAccountKeyCreation "${state}/apply.log"; then
    echo "Your organization blocks service account keys: see Troubleshooting in README.md." >&2
  fi
  rm -f "${state}/apply.log"
  die "the apply failed part way, and what it made costs money: run deploy.sh again, or destroy.sh to remove it"
fi
rm -f "${state}/apply.log"
rm -f "${state}/deploy.tfplan"

# The files.
kubeconfig=${out}/kubeconfig
outputs() { tofu output -json "$1"; }
cluster=$(outputs cluster)
context=$(jq -er .context <<<"${cluster}")
# The plugin by its path, and its credentials by theirs: the Tenir test runs
# with a PATH and an environment of its own.
jq -n --argjson c "${cluster}" --arg plugin "${plugin}" --arg adc "${adc}" '{
  apiVersion: "v1", kind: "Config", "current-context": $c.context,
  clusters: [{name: $c.context, cluster: {server: $c.endpoint, "certificate-authority-data": $c.ca}}],
  contexts: [{name: $c.context, context: {cluster: $c.context, user: $c.context}}],
  users: [{name: $c.context, user: {exec: {
    apiVersion: "client.authentication.k8s.io/v1beta1", command: $plugin,
    args: ["--use_application_default_credentials"],
    env: [{name: "GOOGLE_APPLICATION_CREDENTIALS", value: $adc}],
    interactiveMode: "Never", provideClusterInfo: true}}}]}' >"${kubeconfig}"
docker_config=$(outputs docker_config)
jq -er .push <<<"${docker_config}" >"${out}/registry-push.json"
jq -er .read <<<"${docker_config}" >"${out}/registry-read.json"
outputs bucket_keys | jq -er '"AWS_ACCESS_KEY_ID=\(.id)\nAWS_SECRET_ACCESS_KEY=\(.secret)"' >"${out}/snapshot-keys.env"
bucket=$(outputs bucket)
registry=$(tofu output -raw registry)
snapshot_bucket=$(jq -er .name <<<"${bucket}")
snapshot_region=$(jq -er .region <<<"${bucket}")
{
  echo "# The inputs of the Tenir test, run ${run}. Never push this file."
  printf '%s=%q\n' \
    kubeconfig "${kubeconfig}" \
    context "${context}" \
    registry "${registry}" \
    registry_auth_file "${out}/registry-push.json" \
    registry_read_auth_file "${out}/registry-read.json" \
    snapshot_endpoint https://storage.googleapis.com \
    snapshot_bucket "${snapshot_bucket}" \
    snapshot_region "${snapshot_region}" \
    snapshot_keys_file "${out}/snapshot-keys.env" \
    image_credential_provider_config /etc/srv/kubernetes/cri_auth_config.yaml \
    image_credential_provider_bin_dir /home/kubernetes/bin
} >"${out}/test-inputs.env"
chmod 600 "${out}"/*

# The default StorageClass labels its disks with the run, so that destroy.sh
# finds the ones that the test's volumes leave behind.
k() { kubectl --kubeconfig "${kubeconfig}" --context "${context}" "$@"; }
k apply -f - <<YAML
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: tenir-test
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: pd.csi.storage.gke.io
parameters:
  type: pd-balanced
  labels: purpose=tenir-test,ephemeral=true,tenir-run=${run}
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
reclaimPolicy: Delete
YAML
k annotate --overwrite storageclass standard-rwo storageclass.kubernetes.io/is-default-class=false

# What is free, as Tenir's preflight counts it: allocatable less requested.
k wait --for=condition=Ready nodes --all --timeout=5m
k -n kube-system wait --for=condition=Available deployments --all --timeout=5m || true
free=$(jq -n --slurpfile nodes <(k get nodes -o json) --slurpfile pods <(k get pods -A -o json) -r -f "${root}/free.jq")
echo
echo "Free on the nodes: ${free}"
[[ ${free} != *short* ]] || echo "warning: the test needs 6 CPUs and 8 GiB free"

# The node paths written above, and what Agent Substrate needs of the kernel.
probe=tenir-test-probe
k delete pod "${probe}" --ignore-not-found --wait=true >/dev/null
k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: ${probe}}
spec:
  restartPolicy: Never
  containers:
  - name: probe
    image: busybox:1.37.0
    command: [sh, -c]
    args:
    - |
      uname -r
      for f in /node/etc/srv/kubernetes/cri_auth_config.yaml /node/home/kubernetes/bin/auth-provider-gcp /proc/pressure/memory; do
        if [ -e "\$f" ]; then echo "found \${f#/node}"; else echo "missing \${f#/node}"; fi
      done
    volumeMounts: [{name: node, mountPath: /node, readOnly: true}]
  volumes: [{name: node, hostPath: {path: /}}]
YAML
if k wait --for=jsonpath='{.status.phase}'=Succeeded "pod/${probe}" --timeout=2m >/dev/null; then
  echo "On a node, the kernel and what the test relies on:"
  k logs "${probe}" | sed 's/^/  /'
else
  echo "warning: could not look at a node: the paths of the image credential provider are not checked"
fi
k delete pod "${probe}" --wait=false >/dev/null

echo
echo "The inputs: ${out}/test-inputs.env"
# The flags of both commands, each value quoted for the shell.
flags=$(printf ' %s %q' \
  --kubeconfig "${kubeconfig}" --context "${context}" \
  --registry "${registry}" --registry-auth "${out}/registry-push.json" --registry-read-auth "${out}/registry-read.json" \
  --snapshot-endpoint https://storage.googleapis.com --snapshot-bucket "${snapshot_bucket}" \
  --snapshot-region "${snapshot_region}" --snapshot-keys "${out}/snapshot-keys.env" \
  --image-credential-provider-config /etc/srv/kubernetes/cri_auth_config.yaml \
  --image-credential-provider-bin-dir /home/kubernetes/bin)
echo "Tenir's quickstart, onboarding on this cluster:"
echo "tenir onboard${flags}"
echo "The maintainers' test, in a checkout of tenir-dev/tenir, with TENIR_ONBOARD_SEED set:"
echo "suite/onboard.sh --reset <owner>/<name>${flags}"
echo "When it is done: ${root}/destroy.sh"
