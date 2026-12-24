#!/usr/bin/env bash
# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# Makes what the EKS check measures: the bucket for snapshots, the private
# ECR repository with the sandbox's image in it, and the cluster, with
# eksctl. Refuses to start over what an earlier run left: run the workflow
# with mode teardown-only first.
set -euo pipefail
# shellcheck source=aws/eks-check/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
owns 1 2 3 4 lifecycle

aws_names
say "account ${account}, region ${region}"

# The job makes no role: role.yaml's stack must have made them.
for name in "${roles[@]}"; do
  aws iam get-role --role-name "${name}" >/dev/null 2>&1 ||
    stop "the role ${name} is not there: deploy aws/eks-check/role.yaml in this account first"
done

# Nothing of an earlier run may be there: its state would mix with this one.
if aws eks describe-cluster --name "${cluster}" --region "${region}" >/dev/null 2>&1; then
  stop "the cluster ${cluster} is there from an earlier run: run the workflow with mode teardown-only"
fi
if aws s3api head-bucket --bucket "${bucket}" >/dev/null 2>&1; then
  stop "the bucket ${bucket} is there from an earlier run: run the workflow with mode teardown-only"
fi
if aws ecr describe-repositories --repository-names "${repository}" >/dev/null 2>&1; then
  stop "the repository ${repository} is there from an earlier run: run the workflow with mode teardown-only"
fi

say "the bucket for snapshots, ${bucket}"
if [[ ${region} == us-east-1 ]]; then
  aws s3api create-bucket --bucket "${bucket}" >/dev/null
else
  aws s3api create-bucket --bucket "${bucket}" --create-bucket-configuration "LocationConstraint=${region}" >/dev/null
fi
aws s3api put-public-access-block --bucket "${bucket}" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-tagging --bucket "${bucket}" \
  --tagging 'TagSet=[{Key=purpose,Value=tenir-eks-check},{Key=ephemeral,Value=true}]'

# The node's role, as role.yaml makes it, may pull every image but those of
# this repository. So a pull from it that works came through atelet's own
# role, not the node's.
say "the private repository ${repository}"
aws ecr create-repository --repository-name "${repository}" \
  --tags Key=purpose,Value=tenir-eks-check Key=ephemeral,Value=true >/dev/null

say "the sandbox's image, copied into it"
aws ecr get-login-password --region "${region}" | crane auth login "${registry}" --username AWS --password-stdin
crane copy "${busybox}" "${registry}/${repository}:1.37.0"
digest=$(crane digest "${registry}/${repository}:1.37.0")
echo "${registry}/${repository}@${digest}" >"${work}/image"
fact "Sandbox image" "busybox 1.37.0, ${digest}, in the private repository ${repository}"

say "the cluster, with eksctl"
render "${here}/cluster.yaml" "${work}/cluster.yaml"
cp "${work}/cluster.yaml" "${out}/cluster.yaml"
start=$(date +%s)
record eksctl-create.log eksctl create cluster --config-file "${work}/cluster.yaml" --write-kubeconfig=false
fact "Cluster made in" "$((($(date +%s) - start) / 60)) minutes, by eksctl"

aws eks update-kubeconfig --name "${cluster}" --region "${region}" --kubeconfig "${kubeconfig}" --alias "${context}" >/dev/null
k wait --for=condition=Ready nodes --all --timeout=10m

# The default StorageClass, of gp3 disks that carry the check's tag, so that
# teardown.sh finds any that a volume leaves behind.
k apply -f - <<YAML
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ${storage_class}
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: ebs.csi.aws.com
parameters:
  type: gp3
  tagSpecification_1: "${volume_tag_key}=${volume_tag_value}"
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
reclaimPolicy: Delete
YAML
echo "cluster ${cluster} is up"
