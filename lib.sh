# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# shellcheck shell=bash disable=SC2034
# What deploy.sh and destroy.sh share. Nothing here calls gcloud or reads a
# keychain: every sign-in is gcloud's application default credentials, a file.
umask 077
root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
out=${root}/out
state=${root}/state
vars=${state}/run.tfvars.json
export TF_IN_AUTOMATION=1 CHECKPOINT_DISABLE=1

die() {
  echo "$(basename "$0"): $1" >&2
  exit 1
}

# The tools, and the file that gcloud auth application-default login writes.
# Sets adc and plugin.
need() {
  local tool
  for tool in "$@"; do
    command -v "${tool}" >/dev/null || die "${tool} is needed, and it is not on the PATH: see README.md"
  done
  # Homebrew's gcloud keeps its plugin beside itself, off the PATH.
  plugin=$(command -v gke-gcloud-auth-plugin) || {
    tool=$(command -v gcloud) || die "gke-gcloud-auth-plugin is needed: see README.md"
    tool=$(readlink "${tool}" || echo "${tool}")
    plugin=$(dirname "${tool}")/gke-gcloud-auth-plugin
  }
  [[ ${plugin} == /* && -x ${plugin} ]] || die "gke-gcloud-auth-plugin is needed: see README.md"
  adc=${GOOGLE_APPLICATION_CREDENTIALS:-${CLOUDSDK_CONFIG:-${HOME}/.config/gcloud}/application_default_credentials.json}
  [[ -r ${adc} ]] || die "no ${adc}: run gcloud auth application-default login yourself"
  export GOOGLE_APPLICATION_CREDENTIALS=${adc}
}

# Asks, unless --yes was given. Anything but yes stops.
confirm() {
  local answer
  if [[ -n ${yes} ]]; then return; fi
  printf '%s Type yes to go on: ' "$1"
  read -r answer || answer=""
  [[ ${answer} == yes ]] || die "stopped; nothing was changed"
}
