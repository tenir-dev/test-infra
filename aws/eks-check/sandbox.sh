#!/usr/bin/env bash
# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# Takes one gVisor sandbox, the actor "first", through start, suspend and
# resume, and answers two unknowns on the way:
#
# 3. Does atelet pull a private image from ECR as its own service account?
#    The node's role may not pull from the check's repository (role.yaml). A
#    plain pod of the same image shows that the node itself is refused; the
#    actor then starts from it only if atelet signed in as itself.
# 4. Does a suspend write a snapshot to the S3 bucket, and a resume read it
#    back? A synchronous suspend returns once the snapshot is in the bucket,
#    which the bucket's own listing confirms. A resume on the same node may
#    use the copy the node kept, so the read is shown by a second actor,
#    "second", made from a tag of the first's snapshot: it has never run on
#    any node, so its memory can only come from the bucket.
#
# The sandbox prints "tick <n>" every second, counting in its memory. A
# restored sandbox goes on counting; one that booted afresh starts at 1.
set -euo pipefail
# shellcheck source=aws/eks-check/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
owns 3 4 lifecycle

aws_names
image=$(cat "${work}/image")
started=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# actor_json <name>: the actor as Agent Substrate's API returns it.
actor_json() { ate get actor "$1" -a "${atespace}" -o json; }
# ticks <actor>: the counts its container wrote, oldest first. None is no
# error: the caller judges.
ticks() {
  { timeout 60 kubectl-ate --kubeconfig "${kubeconfig}" --context "${context}" \
    logs actor "$1" -a "${atespace}" --source=containers 2>&1 || true; } |
    tee -a "${out}/$1-log.txt" | grep -o 'tick [0-9][0-9]*' | cut -d' ' -f2 || true
}
last_tick() { ticks "$1" | tail -n 1; }
first_tick() { ticks "$1" | sed -n 1p; }
# s3_list <prefix> <file>: the bucket's objects under the prefix, one a line
# with its size and time. None is an empty file.
s3_list() {
  aws s3api list-objects-v2 --bucket "${bucket}" --prefix "$1" \
    --query 'Contents[].[Key, Size, LastModified]' --output text | { grep -v '^None$' || true; } >"$2"
}

say "a worker pool of two gVisor workers, which comes up meanwhile"
worker_image=$(crane digest "${substrate_images}/ateworker-gvisor:${substrate_tag}")
worker_image=${substrate_images}/ateworker-gvisor@${worker_image}
k apply -f - <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: ${workers}
---
apiVersion: ate.dev/v1
kind: WorkerPool
metadata:
  name: eks-check
  namespace: ${workers}
  labels:
    workload: eks-check
spec:
  replicas: 2
  workerImage: ${worker_image}
  sandboxClasses:
  - name: gvisor
  template:
    resources:
      limits: {cpu: "1", memory: 1Gi}
      requests: {cpu: 250m, memory: 1Gi}
YAML

say "can the node itself pull the private image? A plain pod tries"
k create namespace tenir-eks-check-node-pull --dry-run=client -o yaml | k apply -f - >/dev/null
k -n tenir-eks-check-node-pull delete pod node-pull --ignore-not-found --wait=true >/dev/null
k -n tenir-eks-check-node-pull run node-pull --image="${image}" --restart=Never --command -- sleep 600 >/dev/null
node_pull=unknown
for _ in $(seq 1 40); do
  reason=$(k -n tenir-eks-check-node-pull get pod node-pull -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' || true)
  phase=$(k -n tenir-eks-check-node-pull get pod node-pull -o jsonpath='{.status.phase}' || true)
  case "${reason}:${phase}" in
  ErrImagePull:* | ImagePullBackOff:*) node_pull=refused; break ;;
  *:Running) node_pull=pulled; break ;;
  esac
  sleep 3
done
k -n tenir-eks-check-node-pull get events --field-selector involvedObject.name=node-pull >"${out}/node-pull-events.txt" 2>&1 || true
node_line=$(grep -m 1 -i 'failed to pull\|pulled\|denied\|403' "${out}/node-pull-events.txt" | sed 's/  */ /g' || true)
fact "The node's own pull of the private image" "${node_pull}: ${node_line:-no event}"
k delete namespace tenir-eks-check-node-pull --wait=false >/dev/null

say "atelet and its object-store plugin: the identity they run with"
ateletpod=$(k -n ate-system get pods -l app=atelet -o jsonpath='{.items[0].metadata.name}')
k -n ate-system get pod "${ateletpod}" -o json |
  jq -r '(.spec.initContainers // []) + .spec.containers | .[] | "\(.name): \([.env[]?.name] | join(" "))"' |
  tee "${out}/atelet-environment.txt"
if grep -q AWS_CONTAINER_CREDENTIALS_FULL_URI "${out}/atelet-environment.txt"; then
  fact "Pod Identity in atelet's pod" "its containers carry the Pod Identity variables (atelet-environment.txt)"
else
  fact "Pod Identity in atelet's pod" "no container carries AWS_CONTAINER_CREDENTIALS_FULL_URI (atelet-environment.txt)"
fi

say "the pool's workers"
active=0
for _ in $(seq 1 60); do
  active=$(ate get workers -n "${workers}" 2>/dev/null | grep -c WORKER_STATE_ACTIVE || true)
  ((active >= 2)) && break
  sleep 5
done
record workers.txt ate get workers -n "${workers}"
((active >= 2)) || stop "the pool has ${active} active workers of 2 after 5 minutes (workers.txt)"

say "the atespace, and the template: the private image, memory snapshots"
ate create atespace "${atespace}"
jq -n --arg atespace "${atespace}" --arg image "${image}" '{
  metadata: {atespace: $atespace, name: "ticker"},
  workerSelector: {matchLabels: {workload: "eks-check"}},
  containers: [{
    name: "ticker", image: $image,
    command: ["/bin/sh", "-c", "i=0; while true; do i=$((i + 1)); echo \"tick $i\"; sleep 1; done"]}],
  resources: {limits: {cpuMillicores: 500, memoryBytes: 268435456}},
  snapshotConfig: {
    preferredFidelity: "SNAPSHOT_FIDELITY_MEMORY",
    goldenSnapshotConfig: {mode: "GOLDEN_SNAPSHOT_MODE_DISABLED"}}}' >"${out}/actor-template.json"
ate create actor-template -f "${out}/actor-template.json"

say "start: create the actor first and resume it"
ate create actor first --template ticker -a "${atespace}"
if ! record first-start.txt ate resume actor first -a "${atespace}"; then
  actor_json first >"${out}/first-after-start.json" 2>&1 || true
  k -n ate-system logs "${ateletpod}" -c atelet --tail=2000 >"${out}/atelet.log" 2>&1 || true
  why=$(grep -h -m 1 -i 'unauthorized\|denied\|forbidden\|403\|pull' "${out}/first-start.txt" "${out}/atelet.log" || tail -n 1 "${out}/first-start.txt")
  if grep -qi 'unauthorized\|denied\|forbidden\|403\|credential' <<<"${why}"; then
    answer 3 no "the actor did not start from the private image: ${why} (first-start.txt, atelet.log)"
  else
    answer 3 "not measured" "the actor did not start, for a reason other than the image: ${why} (first-start.txt, atelet.log)"
  fi
  answer 4 "not measured" "the sandbox did not start (first-start.txt)"
  answer lifecycle no "first did not start: ${why} (first-start.txt)"
  exit 1
fi
state=$(actor_json first | jq -r .status.state)
fact "Start" "first resumed from nothing: ${state}"
k -n ate-system logs "${ateletpod}" -c atelet --tail=5000 >"${out}/atelet.log" 2>&1 || true
grep -i 'credential' "${out}/atelet.log" >"${out}/atelet-credential-lines.txt" || true
atelet_line=$(grep -m 1 -i 'resolved image credentials\|credential provider' "${out}/atelet-credential-lines.txt" | cut -c 1-300 || true)
if [[ ${state} != ACTOR_STATE_RUNNING ]]; then
  answer 3 "not measured" "resume returned, but first is ${state}, not running (first-start.txt)"
elif [[ ${node_pull} == refused ]]; then
  answer 3 yes "first runs ${image##*/} from the private repository, which refused the node's own pull (${node_line}); atelet: ${atelet_line:-no line names the credential provider} (node-pull-events.txt, atelet-credential-lines.txt)"
else
  answer 3 "not measured" "first runs the private image, but the node's own pull was ${node_pull}, so the pull cannot be put down to atelet's identity (node-pull-events.txt)"
fi

sleep 15
before=$(last_tick first)
[[ ${before} =~ ^[0-9]+$ ]] || stop "first wrote no tick in 15 seconds; see its logs"
fact "Running" "first counted to ${before}"

say "suspend: a synchronous suspend, which returns once the snapshot is in the bucket"
if ! record first-suspend.txt ate suspend actor first -a "${atespace}" --mode=sync; then
  s3_list "" "${out}/s3-after-suspend.txt"
  why=$(grep -v '^[[:space:]]*$' "${out}/first-suspend.txt" | tail -n 1)
  answer 4 no "the synchronous suspend failed: ${why}; the bucket holds $(grep -c . "${out}/s3-after-suspend.txt" || true) objects (first-suspend.txt, s3-after-suspend.txt)"
  answer lifecycle no "first's synchronous suspend failed: ${why} (first-suspend.txt)"
  exit 1
fi
actor_json first >"${out}/first-suspended.json"
read -r state storage uri < <(jq -r '[.status.state, (.status.snapshots[-1].durableSnapshot.state // "none"),
  (.status.snapshots[-1].durableSnapshot.object.snapshotUri // "none")] | join(" ")' "${out}/first-suspended.json")
s3_list "" "${out}/s3-after-suspend.txt"
objects=$(grep -c . "${out}/s3-after-suspend.txt" || true)
bytes=$(awk '{s += $2} END {print s + 0}' "${out}/s3-after-suspend.txt")
fact "Suspend" "first is ${state}, its snapshot ${storage}, at ${uri}; the bucket holds ${objects} objects, ${bytes} bytes (first-suspended.json, s3-after-suspend.txt)"
written=""
if [[ ${state} == ACTOR_STATE_SUSPENDED && ${storage} == SNAPSHOT_STORAGE_STATE_COMPLETED && ${uri} == "s3://${bucket}/"* ]] && ((objects > 0)); then
  written="the snapshot is COMPLETED at ${uri%/snapshots/*}/…, ${objects} objects and ${bytes} bytes in the bucket"
else
  answer 4 no "after a synchronous suspend, first is ${state} with its snapshot ${storage} at ${uri}, and the bucket holds ${objects} objects (first-suspended.json, s3-after-suspend.txt)"
fi

say "a tag of first's snapshot, which the API server copies within the bucket"
tagged=""
if record tag-create.txt ate create tag first-snapshot -a "${atespace}" --actor first; then
  tagged=yes
  ate get tag first-snapshot -a "${atespace}" -o json >"${out}/tag.json"
  s3_list "" "${out}/s3-tag.txt"
  fact "Tag" "first-snapshot: $(jq -r '.status.snapshot.durableSnapshot.state // "no state"' "${out}/tag.json"), $(grep -c '/tags/' "${out}/s3-tag.txt" || true) objects under tags/ in the bucket (tag.json, s3-tag.txt)"
else
  answer 4 "not measured" "the tag of first's snapshot, which the read from the bucket needs, failed: $(grep -v '^[[:space:]]*$' "${out}/tag-create.txt" | tail -n 1) (tag-create.txt)"
fi

say "resume: first again"
record first-resume.txt ate resume actor first -a "${atespace}"
sleep 5
state=$(actor_json first | jq -r .status.state)
after=$(last_tick first)
if [[ ${state} == ACTOR_STATE_RUNNING && ${after} =~ ^[0-9]+$ ]] && ((after > before)); then
  fact "Resume" "first is running again and went on from tick ${before} to ${after}: its memory came back"
  if [[ -n ${written} ]]; then
    answer lifecycle yes "first started from the private image, counted to ${before}, was suspended with its snapshot in the bucket, and resumed counting on to ${after} (first-*.txt, first-log.txt)"
  else
    answer lifecycle no "first resumed counting on to ${after}, but its suspend did not leave a completed snapshot in the bucket (first-suspended.json)"
  fi
else
  fact "Resume" "first is ${state}, last tick ${after:-none} against ${before} before the suspend: its memory did not come back"
  answer lifecycle no "after its resume, first is ${state} and its last tick is ${after:-none}, not after ${before} (first-resume.txt, first-log.txt)"
fi

if [[ -n ${tagged} ]]; then
  say "the read from the bucket: second, made from the tag, resumed"
  ate create actor second --template ticker --tag first-snapshot -a "${atespace}"
  if ! record second-resume.txt ate resume actor second -a "${atespace}"; then
    why=$(grep -v '^[[:space:]]*$' "${out}/second-resume.txt" | tail -n 1)
    [[ -z ${written} ]] || answer 4 no "${written}, but second, made from a tag of it, did not resume: ${why} (second-resume.txt)"
  fi
  sleep 5
  actor_json second >"${out}/second.json"
  state=$(jq -r .status.state "${out}/second.json")
  from=$(first_tick second)
  fact "Second, from the tag" "${state}, first tick ${from:-none}, where first had counted to at least ${before} before its suspend (second.json)"
fi

# The object-store plugins' own lines, as more evidence of where the
# snapshots went and came from.
k -n ate-system logs "${ateletpod}" -c objectstore-plugin --tail=2000 >"${out}/objectstore-plugin-node.log" 2>&1 || true
k -n ate-system logs deployment/ate-api-server -c objectstore-plugin --tail=2000 >"${out}/objectstore-plugin-control.log" 2>&1 || true

if [[ -n ${written} && -n ${tagged} ]]; then
  if [[ ${state} == ACTOR_STATE_RUNNING && ${from} =~ ^[0-9]+$ ]] && ((from > before)); then
    answer 4 yes "${written}; second, made from a tag of it and never run before, resumed at tick ${from}, after first's ${before} (first-suspended.json, s3-after-suspend.txt, second.json)"
  else
    answer 4 no "${written}, but second, made from a tag of it, is ${state} and its first tick is ${from:-none}, not after ${before}: its memory did not come back from the bucket (second.json)"
  fi
fi

# CloudTrail's own record of who asked ECR for a token, when the role may
# read it. Events can take up to 15 minutes to show, so none is no finding.
if events=$(aws cloudtrail lookup-events --start-time "${started}" \
  --lookup-attributes AttributeKey=EventName,AttributeValue=GetAuthorizationToken --output json 2>&1); then
  who=$(jq -r '[.Events[].CloudTrailEvent | fromjson | .userIdentity.arn] | unique | join(", ")' <<<"${events}")
  fact "CloudTrail, GetAuthorizationToken since the start" "${who:-none yet}"
else
  fact "CloudTrail, GetAuthorizationToken since the start" "not looked up: $(head -n 1 <<<"${events}")"
fi
