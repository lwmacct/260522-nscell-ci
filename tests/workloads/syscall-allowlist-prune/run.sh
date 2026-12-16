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

__main() {
  if [[ "${1:-}" == "cleanup" ]]; then
    __require_cmd docker
    docker rm -f "$_syscall_allowlist_prune_name" >/dev/null 2>&1 || true
    return
  fi

  __require_cmd docker
  __assert_nscell_ready
  __init_ci_dirs
  docker rm -f "$_syscall_allowlist_prune_name" >/dev/null 2>&1 || true
  __build_ci_image "$_syscall_allowlist_prune_image" "${_workload_dir}/workloads/syscall-allowlist-prune" --build-arg "BASE_IMAGE=${_syscall_allowlist_prune_base_image}"

  __log "running legacy syscall allowlist denial validation"
  docker run --rm \
    --name "$_syscall_allowlist_prune_name" \
    --hostname "$_syscall_allowlist_prune_name" \
    --runtime nscell \
    --cgroupns=private \
    "$_syscall_allowlist_prune_image"

  __assert_nscell_ready
  echo "syscall-allowlist-validation-ok"
}

__main "$@"
