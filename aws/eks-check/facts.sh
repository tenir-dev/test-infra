#!/usr/bin/env bash
# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# Records what the bare cluster is, and answers the first unknown: do the
# node's kernel and settings suit the sandboxes? Then runs the released
# Tenir's preflight against it, before anything is installed.
set -euo pipefail
# shellcheck source=aws/eks-check/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
owns 1

aws_names

say "Kubernetes and EKS"
record kubernetes-version.json k version -o json
fact "Kubernetes server" "$(jq -r .serverVersion.gitVersion "${out}/kubernetes-version.json")"
record eks-cluster.json aws eks describe-cluster --name "${cluster}" --region "${region}" --output json
fact "EKS" "$(jq -r '.cluster | "version \(.version), platform \(.platformVersion)"' "${out}/eks-cluster.json")"
for addon in $(aws eks list-addons --cluster-name "${cluster}" --region "${region}" --query 'addons[]' --output text); do
  aws eks describe-addon --cluster-name "${cluster}" --region "${region}" --addon-name "${addon}" \
    --query 'addon.[addonName, addonVersion, status]' --output text
done | tee "${out}/eks-addons.txt"

say "certificates.k8s.io, which Agent Substrate's pod certificates need"
record api-resources-certificates.txt k api-resources --api-group=certificates.k8s.io -o wide
found=()
for resource in clustertrustbundles podcertificaterequests; do
  if awk '{print $1}' "${out}/api-resources-certificates.txt" | grep -qx "${resource}"; then
    found+=("${resource} served")
  else
    found+=("${resource} not served")
  fi
done
joined=$(printf '%s, ' "${found[@]}")
fact "certificates.k8s.io" "${joined%, }"

say "the node"
record nodes.txt k get nodes -o wide
fact "Node" "$(k get nodes -o jsonpath='{range .items[*]}{.metadata.labels.node\.kubernetes\.io/instance-type}, {.status.nodeInfo.osImage}, kernel {.status.nodeInfo.kernelVersion}, {.status.nodeInfo.containerRuntimeVersion}{"\n"}{end}' | sed -n 1p)"

# A pod on the node reads the kernel, the two settings and the pressure
# counters as the node has them, and looks for the node's ECR credential
# provider where nodeadm writes it, which atelet mounts.
k delete pod tenir-eks-check-probe --ignore-not-found --wait=true >/dev/null
k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: tenir-eks-check-probe
  namespace: default
spec:
  restartPolicy: Never
  containers:
  - name: probe
    image: ${busybox}
    command: [sh, -c]
    args:
    - |
      echo "kernel=\$(uname -r)"
      echo "max_user_instances=\$(cat /proc/sys/fs/inotify/max_user_instances)"
      echo "max_user_watches=\$(cat /proc/sys/fs/inotify/max_user_watches)"
      if [ -r /proc/pressure/memory ]; then echo "psi=on"; else echo "psi=off"; fi
      for f in config.json ecr-credential-provider; do
        if [ -e "/provider/\$f" ]; then echo "provider_\$f=found"; else echo "provider_\$f=missing"; fi
      done
    volumeMounts: [{name: provider, mountPath: /provider, readOnly: true}]
  volumes: [{name: provider, hostPath: {path: /etc/eks/image-credential-provider}}]
YAML
k wait --for=jsonpath='{.status.phase}'=Succeeded pod/tenir-eks-check-probe --timeout=3m >/dev/null
record node-probe.txt k logs tenir-eks-check-probe
k delete pod tenir-eks-check-probe --wait=false >/dev/null

value() { sed -n "s/^$1=//p" "${out}/node-probe.txt"; }
kernel=$(value kernel)
instances=$(value max_user_instances)
watches=$(value max_user_watches)
fact "Pressure counters (PSI)" "$(value psi)"
fact "ECR credential provider on the node" "config.json $(value provider_config.json), ecr-credential-provider $(value provider_ecr-credential-provider), in /etc/eks/image-credential-provider"
evidence="kernel ${kernel}, fs.inotify.max_user_instances ${instances}, fs.inotify.max_user_watches ${watches} (node-probe.txt)"
if kernel_meets "${kernel}" && [[ ${instances} =~ ^[0-9]+$ && ${watches} =~ ^[0-9]+$ ]] &&
  ((instances >= 65536 && watches >= 1048576)); then
  answer 1 yes "${evidence}"
else
  answer 1 no "${evidence}; needed: kernel 6.7 or newer, or 6.6.23 or newer, and at least 65536 and 1048576"
fi

# Tenir's preflight only reads, so it runs against the bare cluster. It
# exits 1 when a requirement is not met, which here is a finding.
say "tenir preflight, before anything is installed"
if tenir preflight --kubeconfig "${kubeconfig}" --context "${context}" \
  --snapshot-setting "storage.snapshotLocation=s3://${bucket}/" \
  --snapshot-plugin-env ATE_STORAGE_BACKEND=s3 --snapshot-plugin-env "AWS_REGION=${region}" \
  >"${out}/tenir-preflight.txt" 2>&1; then
  status=0
else
  status=$?
fi
cat "${out}/tenir-preflight.txt"
case ${status} in
0 | 1) fact "tenir preflight (Tenir 0.9.0)" "ran on the bare cluster, exit ${status}: $(grep -v '^[[:space:]]*$' "${out}/tenir-preflight.txt" | tail -n 1)" ;;
*) fact "tenir preflight (Tenir 0.9.0)" "could not run on the bare cluster, exit ${status}: $(grep -v '^[[:space:]]*$' "${out}/tenir-preflight.txt" | tail -n 1)" ;;
esac
