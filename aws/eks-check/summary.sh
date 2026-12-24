#!/usr/bin/env bash
# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# Writes the run's answers as a table to the job's summary and to
# out/eks-check/summary.md: one row for each unknown, with yes, no or not
# measured and the line of evidence, then the facts and the teardown. An
# unknown without an answer is not measured. Last, it takes the account's
# number out of every file under out/eks-check, which is uploaded.
set -euo pipefail
# shellcheck source=aws/eks-check/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

mode=${1:-check}
summary=${out}/summary.md
questions=(
  "1|The node's kernel and settings suit the sandboxes: kernel 6.7 or newer, or 6.6.23 or newer; fs.inotify.max_user_instances 65536 and max_user_watches 1048576"
  "2|Network policies are enforced: a deny-all policy blocks a request"
  "3|atelet pulls a private image from ECR as its own Kubernetes service account"
  "4|A suspend writes a snapshot to a real S3 bucket, and a resume reads it back"
)
# cell <text>: the text, safe in a table cell.
cell() { echo "${1//|/\\|}"; }
# result <file>: "answer<TAB>evidence", or not measured when there is none.
result() {
  if [[ -s $1 ]]; then
    cat "$1"
  else
    printf '%s\t%s\n' "not measured" "the step that answers it did not run or did not finish; see the job's log"
  fi
}

{
  echo "## EKS check: Agent Substrate ${substrate_tag} on Amazon EKS 1.37"
  echo
  if [[ ${mode} == teardown-only ]]; then
    echo "Teardown only: this run measured nothing."
  else
    IFS=$'\t' read -r verdict evidence < <(result "${results}/unknown-lifecycle")
    echo "**One gVisor sandbox through start, suspend and resume: ${verdict}.** $(cell "${evidence}")"
    echo
    echo "| # | Unknown | Answer | Evidence |"
    echo "| --- | --- | --- | --- |"
    for question in "${questions[@]}"; do
      n=${question%%|*}
      IFS=$'\t' read -r verdict evidence < <(result "${results}/unknown-${n}")
      echo "| ${n} | $(cell "${question#*|}") | ${verdict} | $(cell "${evidence}") |"
    done
    if [[ -s ${results}/facts ]]; then
      echo
      echo "### Facts"
      echo
      echo "| What | Found |"
      echo "| --- | --- |"
      while IFS=$'\t' read -r what found; do
        echo "| $(cell "${what}") | $(cell "${found}") |"
      done <"${results}/facts"
    fi
  fi
  echo
  echo "### Teardown"
  echo
  if [[ -s ${results}/teardown ]]; then
    IFS=$'\t' read -r verdict evidence <"${results}/teardown"
    echo "**${verdict}**: ${evidence}"
  else
    echo "**not confirmed**: teardown did not finish. Run the workflow with mode teardown-only."
  fi
  echo
  echo "The evidence is in the run's artifact, eks-check, under the file names given."
} >"${summary}"

# The account's number is in ARNs and names; the artifact of a public
# repository is no place for it.
account=$(cat "${work}/account" 2>/dev/null || true)
if [[ ${account} =~ ^[0-9]{12}$ ]]; then
  { grep -rlI --null "${account}" "${out}" || true; } | xargs -0 -r sed -i "s/${account}/<account>/g"
fi

if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  cat "${summary}" >>"${GITHUB_STEP_SUMMARY}"
fi
cat "${summary}"
