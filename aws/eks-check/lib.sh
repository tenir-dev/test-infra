# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# shellcheck shell=bash disable=SC2034
# What the EKS check's scripts share: the names role.yaml allows, the pinned
# versions, where the evidence goes, and how an answer is written. Nothing
# here calls AWS until a script asks for aws_names.
umask 077
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "${here}/../.." && pwd)
# The evidence, uploaded as the run's artifact. Nothing secret goes here.
out=${root}/out/eks-check
results=${out}/results
# What the run needs and must not upload: the tools, the kubeconfig, upstream.
work=${RUNNER_TEMP:-${TMPDIR:-/tmp}}/eks-check
bin=${work}/bin
kubeconfig=${work}/kubeconfig
checkout=${work}/substrate
export PATH=${bin}:${PATH}

# The names role.yaml allows: the cluster, its stacks, the repository and
# the bucket (see aws_names). And the roles role.yaml makes, which the job
# hands to the cluster and neither makes nor removes.
cluster=tenir-eks-check
context=tenir-eks-check
stack_prefix=eksctl-tenir-eks-check-
roles=(tenir-eks-check-cluster tenir-eks-check-node tenir-eks-check-atelet tenir-eks-check-ate-api-server tenir-eks-check-ebs-csi)
repository=tenir-eks-check/busybox
# Every disk the cluster's StorageClass makes carries this tag.
volume_tag_key=purpose
volume_tag_value=tenir-eks-check
storage_class=tenir-eks-check

# Agent Substrate at the release the check is about, and its images.
substrate_tag=v1.0.1
substrate_commit=20778a6dbb01f13024642851bb592bf67c9fec05
substrate_images=ghcr.io/agent-substrate/substrate
# The sandbox's image, busybox 1.37.0 by digest, from AWS's public mirror of
# Docker's official images. The check copies it into its private repository.
busybox=public.ecr.aws/docker/library/busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
atespace=eks-check
workers=tenir-eks-check-workers

die() {
  echo "$(basename "$0"): $1" >&2
  exit 1
}
say() { echo "== $*"; }

# check.sh sources this file to test its functions, and makes no folder.
[[ -n ${EKS_CHECK_LINT:-} ]] || mkdir -p "${out}" "${results}" "${work}" "${bin}"

# Sets account, partition, region and the names made from them, from the
# role the job took.
aws_names() {
  local identity
  identity=$(aws sts get-caller-identity --output json)
  account=$(jq -er .Account <<<"${identity}")
  partition=$(jq -er '.Arn | split(":")[1]' <<<"${identity}")
  region=${AWS_REGION:?AWS_REGION is not set: the job sets it from vars.EKS_CHECK_REGION}
  bucket=tenir-eks-check-${account}-${region}
  registry=${account}.dkr.ecr.${region}.amazonaws.com
  printf '%s\n' "${account}" >"${work}/account"
}

k() { kubectl --kubeconfig "${kubeconfig}" --context "${context}" "$@"; }
ate() { kubectl-ate --kubeconfig "${kubeconfig}" --context "${context}" "$@"; }

# record <file> <command...>: runs the command, keeps what it printed in
# out/<file>, shows it in the job's log too, and returns its status.
record() {
  local file=${out}/$1
  shift
  "$@" 2>&1 | tee "${file}"
}

# answer <unknown> <yes|no|not measured> <evidence>: one unknown's answer,
# for the summary. The first answer stands.
answer() {
  local file=${results}/unknown-$1
  [[ ! -e ${file} ]] || return 0
  printf '%s\t%s\n' "$2" "${3//$'\n'/ }" >"${file}"
  echo "unknown $1: $2: $3"
}

# fact <what> <found>: a fact the summary lists beside the answers.
fact() {
  printf '%s\t%s\n' "$1" "${2//$'\n'/ }" >>"${results}/facts"
  echo "fact: $1: $2"
}

# owns <unknown...>: the unknowns this script answers. If it stops on an
# error, each of them that has no answer yet is not measured, and says where.
owned=()
owns() {
  owned=("$@")
  set -E
  trap 'stopped "${LINENO}" "${BASH_COMMAND}"' ERR
}
stopped() {
  # The script's own line, below any function of this file that failed in it.
  local n line=${BASH_LINENO[${#BASH_LINENO[@]} - 2]:-$1} text
  text=$(sed -n "${line}p" "$0" | sed 's/^ *//' | cut -c 1-160)
  for n in "${owned[@]}"; do
    answer "${n}" "not measured" "$(basename "$0") stopped at line ${line}, on: ${text:-$2} (see the job's log)"
  done
}
# stop <why>: ends the script, and leaves each unknown it owns that has no
# answer yet not measured, for that reason.
stop() {
  local n
  for n in "${owned[@]}"; do
    answer "${n}" "not measured" "$1"
  done
  die "$1"
}

# kernel_meets <release>: whether a kernel has what Agent Substrate's image
# cache needs, overlayfs's lowerdir+: Linux 6.7 or newer, or 6.6.23 or newer.
kernel_meets() {
  [[ $1 =~ ^([0-9]+)\.([0-9]+)(\.([0-9]+))? ]] || return 1
  local major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]} patch=${BASH_REMATCH[4]:-0}
  ((major > 6 || (major == 6 && minor >= 7) || (major == 6 && minor == 6 && patch >= 23)))
}

# rewrite <file> <awk program> [awk options...]: the file through the
# program, in place, keeping its mode. Fails, and changes nothing, when the
# program exits other than 0.
rewrite() {
  local file=$1 program=$2
  shift 2
  awk "$@" "${program}" "${file}" >"${file}.eks" || {
    rm -f "${file}.eks"
    return 1
  }
  cat "${file}.eks" >"${file}" && rm "${file}.eks"
}

# adapt_manifests <manifests folder> <region>: Agent Substrate's manifests,
# changed where they are GKE's. Fails when a line it changes is not as it was
# in the pinned release.
# - atelet mounts the node's image credential provider from where an EKS
#   node keeps it, instead of GKE's paths, which would be made empty here.
# - Both object-store plugins use S3 in the region, in place of the GCS that
#   upstream writes as a literal. Pod Identity gives them their credentials.
# - The base leaves out the router's PodMonitoring, a kind that only GKE's
#   managed Prometheus defines, whose apply fails on any other cluster.
# shellcheck disable=SC2016 # the $ in single quotes are awk's
adapt_manifests() {
  local dir=$1 region=$2 file
  rewrite "${dir}/atelet.yaml" '
    $0 == "          path: /home/kubernetes/bin" {
      print "          path: /etc/eks/image-credential-provider"
      if ((getline) <= 0 || $0 != "          type: DirectoryOrCreate") bad = 1
      print "          type: Directory"; n++; next
    }
    $0 == "          path: /etc/srv/kubernetes/cri_auth_config.yaml" {
      print "          path: /etc/eks/image-credential-provider/config.json"
      if ((getline) <= 0 || $0 != "          type: FileOrCreate") bad = 1
      print "          type: File"; n++; next
    }
    { print }
    END { if (bad || n != 2) exit 1 }' || return 1
  for file in "${dir}/atelet.yaml" "${dir}/ate-api-server.yaml"; do
    rewrite "${file}" '
      /^ *- name: ATE_STORAGE_BACKEND$/ {
        indent = substr($0, 1, index($0, "-") - 1)
        print
        if ((getline) <= 0 || $0 !~ /^ *value: "gcs"$/) bad = 1
        sub(/"gcs"/, "\"s3\"")
        print
        print indent "- name: AWS_REGION"
        print indent "  value: \"" region "\""
        n++; next
      }
      { print }
      END { if (bad || n != 1) exit 1 }' -v region="${region}" || return 1
  done
  rewrite "${dir}/base/kustomization.yaml" '
    $0 == "  - ../atenet-router-monitoring.yaml" { n++; next }
    { print }
    END { if (n != 1) exit 1 }' || return 1
}

# render <template> <output>: fills the eksctl config's placeholders with
# the run's values, and refuses one left unfilled.
render() {
  sed -e "s|\${REGION}|${region}|g" -e "s|\${ACCOUNT}|${account}|g" \
    -e "s|\${PARTITION}|${partition}|g" "$1" >"$2"
  ! grep -n -F "\${" "$2" || die "$2 has a placeholder left"
}
