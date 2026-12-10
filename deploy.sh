#!/usr/bin/env bash
# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# Makes the test infrastructure on GCP, then writes what the Tenir test needs
# under out/. See README.md. Run again, it changes what is there, and makes
# nothing twice.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
usage="usage: ./deploy.sh [--yes] [--spot] [--nodes <n>] [--machine-type <type>] --project <id> --region <region> --zone <zone>
(or PROJECT, REGION and ZONE in the environment)"

project=${PROJECT:-} region=${REGION:-} zone=${ZONE:-} yes="" spot="" nodes="" machine_type=""
while (($# > 0)); do
  case "$1" in
  --yes) yes=1; shift ;;
  --spot) spot=true; shift ;;
  --project | --region | --zone | --nodes | --machine-type)
    (($# >= 2)) || die "$1 takes a value
${usage}"
    case "$1" in
    --project) project=$2 ;;
    --region) region=$2 ;;
    --zone) zone=$2 ;;
    --nodes) nodes=$2 ;;
    --machine-type) machine_type=$2 ;;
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
[[ -z ${nodes} || ${nodes} =~ ^[1-9][0-9]*$ ]] || die "--nodes takes a number of nodes, 1 or more"
need tofu jq kubectl
cd "${root}"
mkdir -p "${state}" "${out}"
chmod 700 "${state}" "${out}"

# The run's suffix is made once. The state belongs to one project and place.
# The nodes' number, type and kind stay as the first deploy made them: GKE
# makes the cluster anew to change them. A run again needs none of them.
if [[ -s ${vars} ]]; then
  run=$(jq -er .run "${vars}")
  jq -e --arg p "${project}" --arg r "${region}" --arg z "${zone}" \
    '.project == $p and .region == $r and .zone == $z' "${vars}" >/dev/null ||
    die "this checkout holds run ${run}, made in another project, region or zone: destroy it first, or use another checkout"
  was() { jq -r --arg v "$1" 'if has($v) then .[$v] else empty end' "${vars}"; }
  for setting in "node_count:${nodes}:--nodes" "machine_type:${machine_type}:--machine-type" "spot:${spot}:--spot"; do
    IFS=: read -r name given flag <<<"${setting}"
    made=$(was "${name}")
    [[ -z ${given} || -z ${made} || ${given} == "${made}" ]] && continue
    case "${made}" in false) made="without ${flag}" ;; true) made="with ${flag}" ;; *) made="with ${flag} ${made}" ;; esac
    die "run ${run} was made ${made}: GKE would make its cluster anew to change it. Destroy it first, or use another checkout"
  done
  nodes=${nodes:-$(was node_count)} machine_type=${machine_type:-$(was machine_type)} spot=${spot:-$(was spot)}
else
  run=$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')
fi
# variables.tf's defaults, unless given.
nodes=${nodes:-1} machine_type=${machine_type:-e2-standard-8} spot=${spot:-false}
jq -n --arg project "${project}" --arg region "${region}" --arg zone "${zone}" --arg run "${run}" --argjson spot "${spot}" \
  --argjson node_count "${nodes}" --arg machine_type "${machine_type}" \
  '$ARGS.named' >"${vars}.new"
mv "${vars}.new" "${vars}"

tofu init -input=false
tofu plan -input=false -var-file="${vars}" -out="${state}/deploy.tfplan"
confirm "Run ${run}: make this in the project ${project}, with ${nodes} ${machine_type} node(s)? It costs money until ./destroy.sh."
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
    image_credential_provider_bin_dir /home/kubernetes/bin \
    push_secret tenir-registry-push \
    read_secret tenir-registry-read \
    snapshot_secret snapshot-keys
} >"${out}/test-inputs.env"
chmod 600 "${out}"/*

# The StorageClasses label their disks with the run, so that destroy.sh finds
# the ones that the test's volumes leave behind.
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
---
# The same on Standard persistent disks, which a region's SSD quota does not
# count, for Agent Substrate's database: tenir onboard --database-storage-class.
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: tenir-test-standard
provisioner: pd.csi.storage.gke.io
parameters:
  type: pd-standard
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
echo "Free on the nodes:"
echo "${free}"
[[ ${free} != *short* ]] || echo "warning: the test needs 6 CPUs and 8 GiB free on all the nodes together"
[[ ${free} != *"no node fits"* ]] || echo "warning: no node has the 2010m CPU and 1056 MiB that Agent Substrate's database asks for"

# On every node: the node paths written above, and what Agent Substrate needs
# of the kernel: 6.7 or newer, for overlayfs's lowerdir+, and the memory
# pressure counters (PSI). One pod on each node, numbered: a node's name can
# be longer than a pod's hostname may be.
probe() { echo "tenir-test-probe-$1"; }
k delete pod -l app.kubernetes.io/name=tenir-test-probe --ignore-not-found --wait=true >/dev/null
node_names=$(k get nodes -o jsonpath='{.items[*].metadata.name}')
i=0
for node in ${node_names}; do
  i=$((i + 1))
  k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $(probe "${i}")
  labels: {app.kubernetes.io/name: tenir-test-probe}
spec:
  nodeName: ${node}
  restartPolicy: Never
  containers:
  - name: probe
    image: busybox:1.37.0
    command: [sh, -c]
    args:
    - |
      kernel=\$(uname -r)
      major=\${kernel%%.*} rest=\${kernel#*.} minor=\${rest%%[!0-9]*}
      if [ "\$major" -gt 6 ] || { [ "\$major" -eq 6 ] && [ "\$minor" -ge 7 ]; }; then
        echo "found kernel \$kernel, 6.7 or newer: overlayfs takes lowerdir+"
      else
        echo "missing kernel 6.7 or newer, for overlayfs's lowerdir+: it runs \$kernel"
      fi
      if cat /proc/pressure/memory >/dev/null 2>&1; then echo "found /proc/pressure/memory: PSI is on"; else echo "missing /proc/pressure/memory: PSI is off"; fi
      for f in /node/etc/srv/kubernetes/cri_auth_config.yaml /node/home/kubernetes/bin/auth-provider-gcp; do
        if [ -e "\$f" ]; then echo "found \${f#/node}"; else echo "missing \${f#/node}"; fi
      done
    volumeMounts: [{name: node, mountPath: /node, readOnly: true}]
  volumes: [{name: node, hostPath: {path: /}}]
YAML
done
echo "On each node, the kernel and the paths the test relies on:"
i=0
for node in ${node_names}; do
  i=$((i + 1))
  if k wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$(probe "${i}")" --timeout=2m >/dev/null; then
    report=$(k logs "$(probe "${i}")")
    echo "  ${node}:"
    while IFS= read -r line; do echo "    ${line}"; done <<<"${report}"
    [[ ${report} != *missing* ]] || echo "warning: ${node} lacks what the test relies on"
  else
    echo "warning: could not look at ${node}: its kernel and the paths of the image credential provider are not checked"
  fi
done
k delete pod -l app.kubernetes.io/name=tenir-test-probe --wait=false >/dev/null

echo
echo "The inputs: ${out}/test-inputs.env"
q() { printf ' %q' "$@"; }
cluster=(--kubeconfig "${kubeconfig}" --context "${context}")
nodes_sign_in=(--image-credential-provider-config /etc/srv/kubernetes/cri_auth_config.yaml
  --image-credential-provider-bin-dir /home/kubernetes/bin)
# Agent Substrate's database on disks that the region's SSD quota leaves out.
database=(--database-storage-class tenir-test-standard)
# Tenir 0.8.1 and earlier read the credential files themselves.
old_flags=$(q "${cluster[@]}" \
  --registry "${registry}" --registry-auth "${out}/registry-push.json" --registry-read-auth "${out}/registry-read.json" \
  --snapshot-endpoint https://storage.googleapis.com --snapshot-bucket "${snapshot_bucket}" \
  --snapshot-region "${snapshot_region}" --snapshot-keys "${out}/snapshot-keys.env" \
  "${nodes_sign_in[@]}")
echo
echo "Tenir 0.8.1 and earlier, onboarding on this cluster:"
echo "tenir onboard${old_flags}$(q "${database[@]}")"
# Tenir 0.8.2 and later read no credential file: the Secrets are made first,
# by name, and the images copied into the registry, which is the mirror.
echo
echo "Tenir 0.8.2 and later: make the Secrets, copy the images, then onboard:"
echo "kubectl$(q "${cluster[@]}") create namespace tenir-system"
for who in push read; do
  echo "kubectl$(q "${cluster[@]}" -n tenir-system create secret generic "tenir-registry-${who}" \
    --type=kubernetes.io/dockerconfigjson "--from-file=.dockerconfigjson=${out}/registry-${who}.json")"
done
echo "kubectl$(q "${cluster[@]}") create namespace ate-system"
echo "kubectl$(q "${cluster[@]}" -n ate-system create secret generic snapshot-keys "--from-env-file=${out}/snapshot-keys.env")"
echo "tenir copy-images$(q --to "${registry}" --registry-config "${out}/registry-push.json")"
echo "tenir onboard$(q "${cluster[@]}" --registry "${registry}" --mirror "${registry}" --read-secret tenir-registry-read \
  --snapshot-setting "storage.snapshotLocation=s3://${snapshot_bucket}/" --snapshot-setting "storage.bucketName=${snapshot_bucket}" \
  --snapshot-plugin-env ATE_STORAGE_BACKEND=s3 --snapshot-plugin-env AWS_ENDPOINT_URL=https://storage.googleapis.com \
  --snapshot-plugin-env "AWS_REGION=${snapshot_region}" --snapshot-secret snapshot-keys "${nodes_sign_in[@]}" "${database[@]}")"
echo
echo "The maintainers' test, in a checkout of tenir-dev/tenir, with TENIR_ONBOARD_SEED set; its flags are the same for every release:"
echo "suite/onboard.sh --reset <owner>/<name>${old_flags}"
echo "When it is done: ${root}/destroy.sh"
