#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2154

set -euo pipefail

_workload_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_workload_dir="$(cd "${_workload_path}/../.." && pwd)"
_repo_root="$(cd "${_workload_dir}/.." && pwd)"

cd "$_repo_root"

source "${_workload_dir}/library/env.sh"
source "${_workload_dir}/library/readiness.sh"
source "${_workload_dir}/library/images.sh"

__file_attr_gate_count() {
  sudo nscell daemon gate status |
    jq '[.allowCounters[]? | select(.operation == "file_getattr" or .operation == "file_setattr") | .count] | add // 0'
}

__main() {
  local _before_gate _after_gate _before_log

  if [[ "${1:-}" == "cleanup" ]]; then
    __require_cmd docker
    docker rm -f "$_file_attr_name" >/dev/null 2>&1 || true
    return
  fi

  __require_cmd docker
  __require_cmd jq
  __assert_nscell_ready
  __init_ci_dirs
  docker rm -f "$_file_attr_name" >/dev/null 2>&1 || true
  __build_ci_image "$_file_attr_image" "${_workload_dir}/workloads/file-attr" --build-arg "BASE_IMAGE=${_file_attr_base_image}"

  _before_gate="$(__file_attr_gate_count)"
  _before_log="$(sudo cat "$_daemon_log" | wc -l)"

  __log "running file_getattr/file_setattr syscall and ioctl validation"
  docker run --rm \
    --name "$_file_attr_name" \
    --hostname "$_file_attr_name" \
    --runtime nscell \
    --cgroupns=private \
    "$_file_attr_image"

  _after_gate="$(__file_attr_gate_count)"
  if (( _after_gate <= _before_gate )); then
    echo "gate file-attr counters did not increase: before=${_before_gate} after=${_after_gate}" >&2
    return 1
  fi
  if ! sudo tail -n +"$(( _before_log + 1 ))" "$_daemon_log" |
    grep -F "file_setattr denied on managed kernel view" |
    grep -F "/proc/sys/kernel/ostype" >/dev/null; then
    echo "mediator did not log the managed-view file_setattr denial" >&2
    return 1
  fi

  __assert_nscell_ready
  echo "file-attr-validation-ok"
}

__main "$@"
