#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELAY_BASE="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_FILE="${RELAY_BASE}/etc/config.sh"

if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

: "${REMOTE_SSH_TARGET:=gpu-host}"
: "${REMOTE_BASE:=$HOME/labrelay-remote}"
: "${DEFAULT_IMAGE:=nvidia/cuda:12.4.1-cudnn-runtime-ubuntu22.04}"
: "${DEFAULT_RESULTS_MAX_MB:=512}"
: "${POLL_INTERVAL_SECONDS:=10}"

die() {
  printf 'relay: %s\n' "$*" >&2
  exit 1
}

shell_quote() {
  printf '%q' "$1"
}

ensure_relay_tree() {
  mkdir -p \
    "${RELAY_BASE}/jobs" \
    "${RELAY_BASE}/projects" \
    "${RELAY_BASE}/queue/pending" \
    "${RELAY_BASE}/queue/completed" \
    "${RELAY_BASE}/queue/failed" \
    "${RELAY_BASE}/results" \
    "${RELAY_BASE}/state"
}

job_dir() {
  printf '%s/jobs/%s' "$RELAY_BASE" "$1"
}

job_meta_file() {
  printf '%s/meta.env' "$(job_dir "$1")"
}

job_status_file() {
  printf '%s/status' "$(job_dir "$1")"
}

job_result_dir() {
  printf '%s/results/%s' "$RELAY_BASE" "$1"
}

job_exists() {
  [ -d "$(job_dir "$1")" ]
}

read_job_meta() {
  local file
  file="$(job_meta_file "$1")"
  [ -f "$file" ] || die "missing metadata for job $1"
  unset JOB_ID PROJECT_SLUG JOB_NAME IMAGE RESULTS_MAX_MB KEEP_DAYS COMMAND_B64 CREATED_AT COMPLETED_AT_EPOCH EXPIRES_AT_EPOCH
  # shellcheck disable=SC1090
  source "$file"
}

set_job_meta_var() {
  local job_id="$1"
  local key="$2"
  local value="$3"
  local file tmp
  file="$(job_meta_file "$job_id")"
  tmp="$(mktemp)"
  grep -v "^${key}=" "$file" > "$tmp" || true
  printf '%s=%s\n' "$key" "$(shell_quote "$value")" >> "$tmp"
  mv "$tmp" "$file"
}

write_job_status() {
  printf '%s\n' "$2" > "$(job_status_file "$1")"
}

read_job_status() {
  if [ -f "$(job_status_file "$1")" ]; then
    cat "$(job_status_file "$1")"
  else
    printf 'unknown\n'
  fi
}

next_pending_job() {
  find "${RELAY_BASE}/queue/pending" -mindepth 1 -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | sort | head -n 1
}

project_cache_dir() {
  printf '%s/projects/%s/src' "$RELAY_BASE" "$1"
}

ensure_remote_ssh_ready() {
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$REMOTE_SSH_TARGET" 'hostname >/dev/null'
}

remote_job_dir() {
  printf '%s/jobs/%s' "$REMOTE_BASE" "$1"
}

remote_project_dir() {
  printf '%s/projects/%s/src' "$REMOTE_BASE" "$1"
}

cleanup_remote_job_data() {
  ssh "$REMOTE_SSH_TARGET" "rm -rf $(shell_quote "$(remote_job_dir "$1")")" || true
}
