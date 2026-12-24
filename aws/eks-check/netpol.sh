#!/usr/bin/env bash
# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# Answers the second unknown: are network policies enforced on the cluster?
# A client asks a server for a page three times: before a deny-all policy,
# with it, and after it is gone. Enforced means the first and the last get
# the page and the middle one does not.
set -euo pipefail
# shellcheck source=aws/eks-check/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
owns 2

ns=tenir-eks-check-netpol
k delete namespace "${ns}" --ignore-not-found --wait=true >/dev/null
k create namespace "${ns}" >/dev/null
k -n "${ns}" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: server
  labels: {app: server}
spec:
  containers:
  - name: server
    image: ${busybox}
    command: [sh, -c, 'mkdir -p /www && echo reached > /www/index.html && exec httpd -f -p 8080 -h /www']
    ports: [{containerPort: 8080}]
---
apiVersion: v1
kind: Pod
metadata:
  name: client
  labels: {app: client}
spec:
  containers:
  - name: client
    image: ${busybox}
    command: [sleep, "3600"]
YAML
k -n "${ns}" wait --for=condition=Ready pod/server pod/client --timeout=3m >/dev/null
ip=$(k -n "${ns}" get pod server -o jsonpath='{.status.podIP}')

log=${out}/network-policy.txt
: >"${log}"
# ask <label>: one request from the client, with a 5-second limit. Prints
# reached or refused, and logs it with the time.
ask() {
  local got
  if got=$(k -n "${ns}" exec client -- wget -q -T 5 -O - "http://${ip}:8080/" 2>&1) && [[ ${got} == reached ]]; then
    echo "$(date -u +%H:%M:%SZ) $1: reached" >>"${log}"
    echo reached
  else
    echo "$(date -u +%H:%M:%SZ) $1: refused (${got//$'\n'/ })" >>"${log}"
    echo refused
  fi
}
# until_answer <label> <wanted>: asks every 5 seconds for up to 90 seconds,
# until the answer is the wanted one. Prints the last answer and the seconds.
until_answer() {
  local start got
  start=$(date +%s)
  while :; do
    got=$(ask "$1")
    if [[ ${got} == "$2" ]] || (($(date +%s) - start >= 90)); then
      echo "${got} $(($(date +%s) - start))"
      return
    fi
    sleep 5
  done
}

read -r before _ <<<"$(until_answer "no policy" reached)"
if [[ ${before} != reached ]]; then
  cat "${log}"
  answer 2 "not measured" "the client never reached the server without a policy, so a refusal would prove nothing (network-policy.txt)"
  exit 0
fi

k -n "${ns}" apply -f - >/dev/null <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: deny-all
spec:
  podSelector: {}
  policyTypes: [Ingress]
YAML
read -r with seconds_with <<<"$(until_answer "deny-all" refused)"
k -n "${ns}" delete networkpolicy deny-all >/dev/null
read -r after seconds_after <<<"$(until_answer "policy deleted" reached)"
k -n "${ns}" get networkpolicy -o wide >>"${log}" 2>&1 || true
cat "${log}"

if [[ ${with} == refused && ${after} == reached ]]; then
  answer 2 yes "reached with no policy, refused ${seconds_with}s after a deny-all policy, reached again ${seconds_after}s after it was deleted (network-policy.txt)"
elif [[ ${with} == reached ]]; then
  answer 2 no "the client still reached the server 90s after a deny-all ingress policy (network-policy.txt)"
else
  answer 2 "not measured" "refused under the policy, but still refused 90s after it was deleted, so the refusal may have another cause (network-policy.txt)"
fi
k delete namespace "${ns}" --wait=false >/dev/null
