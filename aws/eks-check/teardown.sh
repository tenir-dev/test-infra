#!/usr/bin/env bash
# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# Removes everything the EKS check makes, whether or not the run that made it
# finished: the cluster and its stacks, the Pod Identity associations, the
# disks its volumes left, the repository and the bucket. Then it looks for
# each of them again, writes what is left to leftovers.txt, and fails if
# anything is. Run again, it goes on from where it stopped. The roles stay:
# role.yaml's stack made them, the job may not change them, and they cost
# nothing. Deleting that stack removes them.
set -euo pipefail
# shellcheck source=aws/eks-check/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

aws_names
failures=()
# try <what> <command...>: one removal. A failure is noted, and the rest go on.
try() {
  local what=$1
  shift
  echo "-- ${what}"
  if ! "$@"; then
    failures+=("${what}")
    echo "could not: ${what}" >&2
  fi
}
cluster_exists() { aws eks describe-cluster --name "${cluster}" --region "${region}" >/dev/null 2>&1; }

if cluster_exists; then
  say "the volumes in the cluster, so that the EBS driver deletes their disks"
  if aws eks update-kubeconfig --name "${cluster}" --region "${region}" --kubeconfig "${kubeconfig}" --alias "${context}" >/dev/null; then
    for ns in "${workers}" ate-system; do
      try "delete the namespace ${ns}" k delete namespace "${ns}" --ignore-not-found --wait=true --timeout=5m
    done
  else
    failures+=("reach the cluster to delete its volumes")
  fi

  say "the Pod Identity associations"
  for id in $(aws eks list-pod-identity-associations --cluster-name "${cluster}" --region "${region}" \
    --query 'associations[].associationId' --output text); do
    try "delete the Pod Identity association ${id}" \
      aws eks delete-pod-identity-association --cluster-name "${cluster}" --region "${region}" --association-id "${id}" --output text
  done

  say "the cluster, with eksctl"
  try "delete the cluster with eksctl" record eksctl-delete.log \
    eksctl delete cluster --name "${cluster}" --region "${region}" --wait --disable-nodegroup-eviction
fi

# What eksctl left: a stack it could not delete, or one of a run that died
# before eksctl knew of it.
# The cluster's own stack comes last: the others use its network.
stacks() {
  aws cloudformation list-stacks --region "${region}" --output text \
    --query "StackSummaries[?starts_with(StackName, '${stack_prefix}') && StackStatus != 'DELETE_COMPLETE'].StackName" |
    tr '\t' '\n' | awk 'NF && /-cluster$/ { last = last $0 "\n"; next } NF { print } END { printf "%s", last }'
}
for stack in $(stacks); do
  say "the stack ${stack}"
  try "delete the stack ${stack}" aws cloudformation delete-stack --region "${region}" --stack-name "${stack}"
  try "wait for the stack ${stack} to go" aws cloudformation wait stack-delete-complete --region "${region}" --stack-name "${stack}"
done

# The disks of volumes that the cluster went without: they come free once
# their node is gone.
volumes() {
  aws ec2 describe-volumes --region "${region}" --output text --query 'Volumes[].[VolumeId, State]' \
    --filters "Name=tag:${volume_tag_key},Values=${volume_tag_value}"
}
for _ in $(seq 1 30); do
  volumes | grep -qv available || break
  sleep 10
done
freed=$(volumes | awk '$2 == "available" { print $1 }') || {
  failures+=("list the disks")
  freed=
}
for id in ${freed}; do
  say "the disk ${id}"
  try "delete the disk ${id}" aws ec2 delete-volume --region "${region}" --volume-id "${id}"
done
if [[ -n ${freed} ]]; then
  # shellcheck disable=SC2086 # one argument for each disk
  try "wait for the disks to go" aws ec2 wait volume-deleted --region "${region}" --volume-ids ${freed}
fi

if aws ecr describe-repositories --repository-names "${repository}" >/dev/null 2>&1; then
  say "the repository ${repository}"
  try "delete the repository ${repository}" aws ecr delete-repository --repository-name "${repository}" --force --output text
fi

if aws s3api head-bucket --bucket "${bucket}" >/dev/null 2>&1; then
  say "the bucket ${bucket}, emptied first"
  try "empty the bucket" aws s3 rm "s3://${bucket}" --recursive --only-show-errors
  { aws s3api list-multipart-uploads --bucket "${bucket}" --output text \
    --query 'Uploads[].[Key, UploadId]' || true; } | while read -r key upload; do
    [[ ${key} == None || -z ${upload} ]] ||
      aws s3api abort-multipart-upload --bucket "${bucket}" --key "${key}" --upload-id "${upload}" || true
  done
  try "delete the bucket" aws s3api delete-bucket --bucket "${bucket}"
fi

say "what is left"
left=${out}/leftovers.txt
: >"${left}"
# gone <what> <error that means gone> <command...>: notes <what> as left when
# the command finds it, or when it fails for another reason than its absence.
gone() {
  local what=$1 absent=$2 said
  shift 2
  if said=$("$@" 2>&1); then
    echo "${what}" >>"${left}"
  elif ! grep -q -E "${absent}" <<<"${said}"; then
    echo "${what}, perhaps: could not tell, $(head -n 1 <<<"${said}")" >>"${left}"
  fi
}
# listed <what> <command...>: notes each name the command lists as left, and
# <what> when the command fails.
listed() {
  local what=$1 said name
  shift
  if said=$("$@" 2>&1); then
    for name in ${said}; do echo "${what} ${name}" >>"${left}"; done
  else
    echo "${what}s, perhaps: could not list them, $(head -n 1 <<<"${said}")" >>"${left}"
  fi
}
gone "cluster ${cluster}" ResourceNotFoundException aws eks describe-cluster --name "${cluster}" --region "${region}"
listed stack stacks
listed instance aws ec2 describe-instances --region "${region}" --output text \
  --query 'Reservations[].Instances[].InstanceId' \
  --filters "Name=instance-state-name,Values=pending,running,stopping,stopped"
# The account holds nothing but the check, so these look at all of the
# region, whatever tags a thing carries.
listed cluster aws eks list-clusters --region "${region}" --output text --query 'clusters[]'
listed disk aws ec2 describe-volumes --region "${region}" --output text --query 'Volumes[].VolumeId'
listed address aws ec2 describe-addresses --region "${region}" --output text --query 'Addresses[].AllocationId'
listed "NAT gateway" aws ec2 describe-nat-gateways --region "${region}" --output text \
  --query 'NatGateways[].NatGatewayId' --filter "Name=state,Values=pending,available"
listed "load balancer" aws elbv2 describe-load-balancers --region "${region}" --output text \
  --query 'LoadBalancers[].LoadBalancerName'
listed network aws ec2 describe-vpcs --region "${region}" --output text --query 'Vpcs[].VpcId' \
  --filters "Name=tag:alpha.eksctl.io/cluster-name,Values=${cluster}"
gone "repository ${repository}" RepositoryNotFoundException aws ecr describe-repositories --repository-names "${repository}"
gone "bucket ${bucket}" '404|Not Found' aws s3api head-bucket --bucket "${bucket}"

if [[ -s ${left} ]]; then
  printf '%s\t%s\n' "left" "$(paste -sd ';' "${left}" | sed 's/;/; /g')" >"${results}/teardown"
  cat "${left}"
  die "something is left: run the workflow again with mode teardown-only"
fi
if ((${#failures[@]} > 0)); then
  printf '%s\t%s\n' "clean" "nothing is left, though these steps failed on the way: ${failures[*]}" >"${results}/teardown"
else
  printf '%s\t%s\n' "clean" "nothing is left: no cluster, stack, instance, disk, network, repository or bucket of the check" >"${results}/teardown"
fi
echo "nothing is left"
