#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2154

set -euo pipefail

_workload_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_workload_dir="$(cd "${_workload_path}/../.." && pwd)"
_repo_root="$(cd "${_workload_dir}/.." && pwd)"

cd "$_repo_root"

source "${_workload_dir}/library/env.sh"
source "${_workload_dir}/library/readiness.sh"
source "${_workload_dir}/library/diagnostics.sh"
source "${_workload_dir}/library/images.sh"

__cleanup() {
  docker rm -f \
    "$_shared_netns_secondary_name" \
    "$_shared_netns_primary_name" \
    >/dev/null 2>&1 || true
}

__assert_running() {
  docker inspect "$1" --format '{{.State.Running}}' | grep -qx true
}

__wait_for_shared_http() {
  local _attempt _output

  for _attempt in $(seq 1 30); do
    if ! __assert_running "$_shared_netns_primary_name"; then
      __container_logs "$_shared_netns_primary_name"
      echo "shared network namespace primary container exited while waiting for HTTP readiness" >&2
      return 1
    fi
    if _output="$(docker exec "$_shared_netns_secondary_name" wget -qO- http://127.0.0.1:8080/ 2>/dev/null)"; then
      printf '%s' "$_output"
      return 0
    fi
    sleep 0.5
  done

  docker exec "$_shared_netns_secondary_name" wget -qO- http://127.0.0.1:8080/
}

__main() {
  local _http_output _secondary_proc_net

  if [[ "${1:-}" == "cleanup" ]]; then
    __cleanup
    return
  fi

  __require_cmd docker
  __assert_nscell_ready
  __init_ci_dirs
  trap __cleanup EXIT
  __cleanup

  __ensure_host_image "$_oci_base_image"
  __log "starting primary container for shared network namespace validation"
  docker run -d \
    --name "$_shared_netns_primary_name" \
    --hostname shared-netns-primary \
    --runtime nscell \
    "$_oci_base_image" \
    /bin/sh -c 'mkdir /www; printf shared-netns-ok > /www/index.html; exec python3 -m http.server 8080 --directory /www' \
    >/dev/null

  if ! __assert_running "$_shared_netns_primary_name"; then
    __container_logs "$_shared_netns_primary_name"
    echo "shared network namespace primary container exited before validation" >&2
    exit 1
  fi

  __log "joining a second NSCell container to the primary network namespace"
  docker run -d \
    --name "$_shared_netns_secondary_name" \
    --runtime nscell \
    --network "container:$_shared_netns_primary_name" \
    "$_oci_base_image" \
    tail -f /dev/null >/dev/null

  _http_output="$(__wait_for_shared_http)"
  printf 'shared-netns-http=%q\n' "$_http_output"
  if [[ "$_http_output" != "shared-netns-ok" ]]; then
    echo "secondary container could not reach the primary loopback service" >&2
    exit 1
  fi

  _secondary_proc_net="$(docker exec \
    "$_shared_netns_secondary_name" \
    cat /proc/sys/net/ipv4/ping_group_range)"
  printf 'shared-netns-proc=%q\n' "$_secondary_proc_net"
  if [[ -z "$_secondary_proc_net" ]]; then
    echo "secondary shared-network container could not read procfs network state" >&2
    exit 1
  fi

  __log "keeping the shared namespace alive after primary container removal"
  docker rm -f "$_shared_netns_primary_name" >/dev/null
  __assert_running "$_shared_netns_secondary_name"
  if ! docker exec "$_shared_netns_secondary_name" \
    test -r /proc/sys/net/ipv4/ping_group_range; then
    echo "secondary shared-network container lost procfs network state" >&2
    exit 1
  fi

  if sudo grep -Eq 'panic|runtime error: invalid memory address' "$_daemon_log"; then
    echo "daemon log contains a crash after shared network namespace use" >&2
    sudo tail -100 "$_daemon_log" >&2
    exit 1
  fi
  __assert_nscell_ready

  trap - EXIT
  __cleanup
  echo "shared-netns-lifecycle-validation-ok"
}

__main "$@"
