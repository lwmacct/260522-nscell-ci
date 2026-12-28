#!/usr/bin/env bash
# shellcheck disable=all

set -euo pipefail

_workload_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_workload_dir="$(cd "${_workload_path}/../.." && pwd)"
_repo_root="$(cd "${_workload_dir}/.." && pwd)"

cd "$_repo_root"

source "${_workload_dir}/library/env.sh"
source "${_workload_dir}/library/readiness.sh"
source "${_workload_dir}/library/images.sh"
source "${_workload_dir}/library/oci.sh"
source "${_workload_dir}/library/metrics.sh"

_identity_bundle="${_volume_root}/container-security-policy/invalid-host-root-map"
_identity_id="container-security-host-root-map${_workload_resource_id:+-${_workload_resource_id}}"
_identity_export_name="nscell-oci-export-identity${_workload_resource_id:+-${_workload_resource_id}}"

__require_bpf_lsm() {
  if sudo nscell daemon gate status |
    jq -e '.attached == true and .features.lsmActive == true and .auditEnabled == true' >/dev/null; then
    __log "strict BPF LSM policy and audit checks required"
    return
  fi
  echo "strict BPF LSM gate with audit is required for container-security-policy" >&2
  sudo nscell daemon gate status >&2 || true
  exit 1
}

__check_devices() {
  local _name="$1" _pid

  __log "checking effective cgroup device policy for ${_name}"
  _pid="$(docker inspect "$_name" --format '{{.State.Pid}}')"
  if [[ ! "$_pid" =~ ^[1-9][0-9]*$ ]]; then
    echo "invalid container init pid for ${_name}: ${_pid}" >&2
    exit 1
  fi
  sudo python3 - "$_pid" <<'PY'
import ctypes
import errno
import os
import struct
import sys

pid = int(sys.argv[1])
with open(f"/proc/{pid}/cgroup", encoding="utf-8") as cgroup_file:
    entry = cgroup_file.readline().strip()
parts = entry.split(":", 2)
if len(parts) != 3 or parts[0] != "0" or parts[1] != "":
    raise SystemExit(f"unexpected unified cgroup entry for pid {pid}: {entry!r}")

path = "/sys/fs/cgroup" + parts[2]
machine = os.uname().machine
if machine in ("x86_64", "amd64"):
    sys_bpf = 321
elif machine in ("aarch64", "arm64"):
    sys_bpf = 280
else:
    raise SystemExit(f"unsupported architecture for bpf syscall: {machine}")

BPF_PROG_QUERY = 16
BPF_CGROUP_DEVICE = 6
BPF_F_QUERY_EFFECTIVE = 1
capacity = 64
program_ids = (ctypes.c_uint32 * capacity)()
attr = bytearray(64)
target_fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
try:
    struct.pack_into(
        "<IIIIQI",
        attr,
        0,
        target_fd,
        BPF_CGROUP_DEVICE,
        BPF_F_QUERY_EFFECTIVE,
        0,
        ctypes.addressof(program_ids),
        capacity,
    )
    libc = ctypes.CDLL(None, use_errno=True)
    libc.syscall.restype = ctypes.c_long
    ctypes.set_errno(0)
    result = libc.syscall(
        sys_bpf,
        BPF_PROG_QUERY,
        (ctypes.c_char * len(attr)).from_buffer(attr),
        len(attr),
    )
    error = ctypes.get_errno()
finally:
    os.close(target_fd)
count = struct.unpack_from("<I", attr, 24)[0]
if result != 0:
    name = errno.errorcode.get(error, "unknown")
    raise SystemExit(f"BPF_PROG_QUERY({path}) failed: errno={error} ({name})")
if count == 0:
    raise SystemExit(f"no effective BPF_CGROUP_DEVICE program attached to {path}")
print(f"device-cgroup-policy-ok cgroup={path} programs={count}")
PY
  echo "cgroup-device-policy-ok ${_name}"
}

__run_probe() {
  local _name="$1"
  local _check="$2"

  docker exec "$_name" nscell-ci-container-security-policy-probe "$_check"
}

__check_process_identity_isolation() {
  local _name="$1"
  local _pid _host_id _kind _ns _host_ns _container_ns

  __run_probe "$_name" process-identity-isolation
  _pid="$(docker inspect "$_name" --format '{{.State.Pid}}')"
  if [[ ! "$_pid" =~ ^[1-9][0-9]*$ ]]; then
    echo "invalid container init pid for ${_name}: ${_pid}" >&2
    exit 1
  fi

  for _kind in Uid Gid; do
    _host_id="$(sudo awk -v _kind="${_kind}:" '$1 == _kind { print $3; exit }' "/proc/${_pid}/status")"
    if [[ ! "$_host_id" =~ ^[0-9]+$ ]] || [[ "$_host_id" == "0" ]]; then
      echo "container init maps to invalid host ${_kind,,}: ${_host_id}" >&2
      exit 1
    fi
  done

  for _ns in user mnt pid ipc uts net cgroup; do
    _host_ns="$(sudo readlink "/proc/1/ns/${_ns}")"
    _container_ns="$(sudo readlink "/proc/${_pid}/ns/${_ns}")"
    if [[ -z "$_host_ns" || -z "$_container_ns" || "$_host_ns" == "$_container_ns" ]]; then
      echo "container ${_name} shares host ${_ns} namespace: ${_container_ns}" >&2
      exit 1
    fi
  done
  echo "process-namespace-isolation-ok ${_name} pid=${_pid}"
}

__check_host_root_mapping_rejected() {
  local _config_tmp _create_log

  __log "checking rejection of process mappings to host uid/gid 0"
  __remove_oci_container "$_oci_runtime_root" "$_identity_id"
  __remove_oci_bundle "$_identity_bundle"
  __prepare_oci_bundle \
    "$_oci_base_image" \
    "$_identity_bundle" \
    '["/bin/sh", "-c", "sleep 30"]' \
    "$_identity_export_name"

  _config_tmp="$(mktemp)"
  _create_log="${_log_root}/container-security-host-root-map.log"
  sudo jq \
    '.linux.uidMappings = [{"containerID": 0, "hostID": 0, "size": 65536}]
      | .linux.gidMappings = [{"containerID": 0, "hostID": 0, "size": 65536}]' \
    "${_identity_bundle}/config.json" >"$_config_tmp"
  sudo install -m 0600 "$_config_tmp" "${_identity_bundle}/config.json"
  rm -f "$_config_tmp"

  if sudo nscell --root "$_oci_runtime_root" create \
    --bundle "$_identity_bundle" "$_identity_id" >"$_create_log" 2>&1; then
    echo "OCI create accepted process uid/gid mappings to host ID 0" >&2
    exit 1
  fi
  if ! grep -Eq 'host ID 0|breaks container isolation' "$_create_log"; then
    echo "OCI create failed without the expected host-root mapping rejection" >&2
    cat "$_create_log" >&2
    exit 1
  fi
  if sudo test -e "${_oci_runtime_root}/${_identity_id}" || __container_capability_exists "$_identity_id"; then
    echo "rejected host-root mapping left runtime or capability state" >&2
    exit 1
  fi
  echo "host-root-process-mapping-rejected-ok"
}

__assert_bpf_mount_audit() {
  local _log_start="$1"
  local _fs_type="$2"
  local _deadline _log

  _deadline=$((SECONDS + 15))
  while ((SECONDS <= _deadline)); do
    _log="$(tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null || true)"
    if awk \
      -v _fs_type="name=${_fs_type}" \
      'index($0, "BPF LSM gate audit event") &&
			 index($0, "operation=mount") &&
			 index($0, "decision=deny") &&
			 index($0, "reason=policy") &&
			 index($0, _fs_type) { found = 1 }
			 END { exit !found }' <<<"$_log"; then
      return 0
    fi
    sleep 0.5
  done

  echo "missing BPF LSM mount deny audit for fs_type=${_fs_type}" >&2
  tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null |
    grep -E 'BPF LSM gate audit event|slow seccomp notification|mount denied|operation=mount|fs_type=' |
    tail -160 >&2 || true
  exit 1
}

__assert_unsafe_mount_audits() {
  local _log_start="$1"
  local _fs_type

  for _fs_type in securityfs debugfs tracefs configfs; do
    __assert_bpf_mount_audit "$_log_start" "$_fs_type"
  done
}

__assert_bpf_kernel_interface_audit() {
  local _log_start="$1"
  local _file_name="$2"
  local _deadline _log

  _deadline=$((SECONDS + 15))
  while ((SECONDS <= _deadline)); do
    _log="$(tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null || true)"
    if awk \
      -v _file_name="file_name=${_file_name}" \
      'index($0, "BPF LSM gate audit event") &&
			 (index($0, "operation=file_open") || index($0, "operation=inode_permission")) &&
			 index($0, "decision=deny") &&
			 index($0, "reason=kernel-interface") &&
			 (_file_name == "file_name=" || index($0, _file_name)) { found = 1 }
			 END { exit !found }' <<<"$_log"; then
      return 0
    fi
    sleep 0.5
  done

  echo "missing BPF LSM kernel-interface deny audit for file_name=${_file_name}" >&2
  tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null |
    grep -E 'BPF LSM gate audit event|operation=(file_open|inode_permission)|kernel-interface|file_name=' |
    tail -160 >&2 || true
  exit 1
}

__assert_kernel_interface_audits() {
  local _log_start="$1"
  local _probe_output="$2"
  local _file_name

  for _file_name in lsm securityfs debugfs tracefs configfs; do
    if ! grep -q "kernel-interface-denied ${_file_name}" <<<"$_probe_output"; then
      continue
    fi
    case "$_file_name" in
    securityfs | debugfs | tracefs | configfs)
      __assert_bpf_kernel_interface_audit "$_log_start" ""
      ;;
    *)
      __assert_bpf_kernel_interface_audit "$_log_start" "$_file_name"
      ;;
    esac
  done
}

__assert_bpf_task_audit() {
  local _log_start="$1"
  local _operation="$2"
  local _reason="$3"
  local _deadline _log

  _deadline=$((SECONDS + 15))
  while ((SECONDS <= _deadline)); do
    _log="$(tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null || true)"
    if awk \
      -v _operation="operation=${_operation}" \
      -v _reason="reason=${_reason}" \
      'index($0, "BPF LSM gate audit event") &&
			 index($0, _operation) &&
			 index($0, "decision=deny") &&
			 index($0, _reason) { found = 1 }
			 END { exit !found }' <<<"$_log"; then
      return 0
    fi
    sleep 0.5
  done

  echo "missing BPF LSM task deny audit for operation=${_operation} reason=${_reason}" >&2
  tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null |
    grep -E 'BPF LSM gate audit event|operation=(signal|ptrace)|target_' |
    tail -160 >&2 || true
  exit 1
}

__assert_no_bpf_task_audit() {
  local _log_start="$1"
  local _log

  sleep 0.5
  _log="$(tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null || true)"
  if awk \
    'index($0, "BPF LSM gate audit event") &&
		 (index($0, "operation=signal") || index($0, "operation=ptrace")) &&
		 index($0, "container_hash=0000000000000000") { found = 1 }
		 END { exit !found }' <<<"$_log"; then
    echo "host task operation unexpectedly produced BPF LSM task audit" >&2
    awk \
      'index($0, "BPF LSM gate audit event") &&
			 (index($0, "operation=signal") || index($0, "operation=ptrace")) &&
			 index($0, "container_hash=0000000000000000") { print }' <<<"$_log" >&2 || true
    exit 1
  fi
}

__assert_bpf_module_audit() {
  local _log_start="$1"
  local _decision="$2"
  local _name="$3"
  local _deadline _log

  _deadline=$((SECONDS + 15))
  while ((SECONDS <= _deadline)); do
    _log="$(tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null || true)"
    if awk \
      -v _decision="decision=${_decision}" \
      -v _name="name=${_name}" \
      'index($0, "BPF LSM gate audit event") &&
			 index($0, "operation=module_request") &&
			 index($0, _decision) &&
			 index($0, _name) { found = 1 }
			 END { exit !found }' <<<"$_log"; then
      return 0
    fi
    sleep 0.5
  done

  echo "missing BPF LSM module audit for decision=${_decision} name=${_name}" >&2
  tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null |
    grep -E 'BPF LSM gate audit event|operation=module_request' |
    tail -160 >&2 || true
  exit 1
}

__container_cgroup_path() {
  local _name="$1"
  local _pid _rel _candidate _match
  local -a _matches=()

  _pid="$(docker inspect "$_name" --format '{{.State.Pid}}')"
  _rel="$(awk -F: '$1 == "0" { print $3; exit }' "/proc/${_pid}/cgroup")"
  _candidate="/sys/fs/cgroup${_rel}"
  if [[ -f "${_candidate}/cgroup.procs" ]] &&
    grep -Fxq -- "$_pid" "${_candidate}/cgroup.procs"; then
    printf '%s\n' "$_candidate"
    return
  fi

  while IFS= read -r _match; do
    _matches+=("${_match%/cgroup.procs}")
  done < <(
    find /sys/fs/cgroup -type f -name cgroup.procs \
      -exec grep -lFx -- "$_pid" {} + 2>/dev/null
  )
  if ((${#_matches[@]} != 1)); then
    echo "unable to resolve unique cgroup for ${_name} pid=${_pid} proc-path=${_rel}" >&2
    printf 'matching cgroups: %s\n' "${_matches[*]:-none}" >&2
    findmnt -T /sys/fs/cgroup >&2 || true
    return 1
  fi
  printf '%s\n' "${_matches[0]}"
}

__run_task_op_from_cgroup() {
  local _source_cgroup="$1"
  local _target_pid="$2"
  local _operation="$3"

  python3 - "$_source_cgroup" "$_target_pid" "$_operation" <<'PY'
import ctypes
import errno
import os
import signal
import sys

source_cgroup = sys.argv[1]
target_pid = int(sys.argv[2])
operation = sys.argv[3]

with open(os.path.join(source_cgroup, "cgroup.procs"), "w", encoding="ascii") as f:
    f.write(str(os.getpid()))

if operation == "signal":
    try:
        os.kill(target_pid, signal.SIGCONT)
    except PermissionError:
        sys.exit(1)
    sys.exit(0)

if operation != "ptrace":
    raise RuntimeError(f"unknown task operation: {operation}")

libc = ctypes.CDLL(None, use_errno=True)
PTRACE_ATTACH = 16
PTRACE_DETACH = 17
rc = libc.ptrace(PTRACE_ATTACH, target_pid, 0, 0)
if rc == 0:
    libc.ptrace(PTRACE_DETACH, target_pid, 0, 0)
    sys.exit(0)
err = ctypes.get_errno()
if err == errno.EPERM:
    sys.exit(1)
raise OSError(err, os.strerror(err))
PY
}

__spawn_task_target_in_cgroup() {
  local _target_cgroup="$1"
  local _warm_task_storage="${2:-false}"

  python3 - "$_target_cgroup" "$_warm_task_storage" <<'PY' >/dev/null 2>&1 &
import os
import sys
import time

target_cgroup = sys.argv[1]
warm_task_storage = sys.argv[2] == "true"
with open(os.path.join(target_cgroup, "cgroup.procs"), "w", encoding="ascii") as f:
    f.write(str(os.getpid()))
if warm_task_storage:
    try:
        os.getxattr("/tmp", b"security.capability")
    except OSError:
        pass
time.sleep(3600)
PY
  printf '%s\n' "$!"
}

__expect_task_op_denied() {
  local _source_cgroup="$1"
  local _target_pid="$2"
  local _operation="$3"
  local _status

  set +e
  __run_task_op_from_cgroup "$_source_cgroup" "$_target_pid" "$_operation"
  _status="$?"
  set -e
  if [[ "$_status" -eq 0 ]]; then
    echo "NSCell task operation ${_operation} unexpectedly succeeded" >&2
    exit 1
  fi
  if [[ "$_status" -ne 1 ]]; then
    echo "NSCell task operation ${_operation} failed with status ${_status}, want EPERM status 1" >&2
    exit 1
  fi
}

__assert_bpf_xattr_audit() {
  local _log_start="$1"
  local _operation="$2"
  local _decision="$3"
  local _xattr_name="$4"
  local _deadline _log

  _deadline=$((SECONDS + 15))
  while ((SECONDS <= _deadline)); do
    _log="$(tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null || true)"
    if awk \
      -v _operation="operation=${_operation}" \
      -v _decision="decision=${_decision}" \
      -v _xattr_name="name=${_xattr_name}" \
      'index($0, "BPF LSM gate audit event") &&
			 index($0, _operation) &&
			 index($0, _decision) &&
			 index($0, _xattr_name) { found = 1 }
			 END { exit !found }' <<<"$_log"; then
      return 0
    fi
    sleep 0.5
  done

  echo "missing BPF LSM xattr audit for operation=${_operation} decision=${_decision} name=${_xattr_name}" >&2
  tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null |
    grep -E 'BPF LSM gate audit event|operation=.*xattr|name=' |
    tail -160 >&2 || true
  exit 1
}

__assert_xattr_negative_audits() {
  local _log_start="$1"

  __assert_bpf_xattr_audit "$_log_start" setxattr deny user.nscell_ci_denied
  __assert_bpf_xattr_audit "$_log_start" getxattr deny user.nscell_ci_denied
  __assert_bpf_xattr_audit "$_log_start" removexattr deny user.nscell_ci_denied
}

__assert_no_bpf_xattr_audit() {
  local _log_start="$1"
  local _operation="$2"
  local _decision="$3"
  local _xattr_name="$4"
  local _deadline _log

  _deadline=$((SECONDS + 3))
  while ((SECONDS <= _deadline)); do
    _log="$(tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null || true)"
    if awk \
      -v _operation="operation=${_operation}" \
      -v _decision="decision=${_decision}" \
      -v _xattr_name="name=${_xattr_name}" \
      'index($0, "BPF LSM gate audit") &&
			 index($0, _operation) &&
			 index($0, _decision) &&
			 index($0, _xattr_name) {
				for (i = 1; i <= NF; i++) {
					if ($i == _xattr_name) {
						found = 1
					}
				}
			}
		 END { exit !found }' <<<"$_log"; then
      echo "unexpected BPF LSM xattr audit for operation=${_operation} decision=${_decision} name=${_xattr_name}" >&2
      grep -F "name=${_xattr_name}" <<<"$_log" >&2 || true
      exit 1
    fi
    sleep 0.5
  done
}

__assert_xattr_selinux_label_audits() {
  local _log_start="$1"

  __assert_no_bpf_xattr_audit "$_log_start" getxattr deny security.selinux
  __assert_bpf_xattr_audit "$_log_start" getxattr deny security.selinuxx
}

# The trusted-overlay xattr allow path is counted in BPF instead of streamed:
# one image build produces thousands of them, so they no longer become log lines.
__allow_counter() {
  local _operation="$1"

  nscell daemon gate status 2>/dev/null |
    jq -r --arg operation "$_operation" \
      '[.allowCounters[]? | select(.operation == $operation and .decision == "allow") | .count] | add // 0'
}

__assert_allow_counter_incremented() {
  local _operation="$1"
  local _before="$2"
  local _deadline=$((SECONDS + 15))
  local _now=""

  while ((SECONDS <= _deadline)); do
    _now="$(__allow_counter "$_operation" || printf '0')"
    if [[ "${_now:-0}" -gt "${_before:-0}" ]]; then
      echo "allow-counter-ok operation=${_operation} before=${_before} after=${_now}"
      return 0
    fi
    sleep 0.5
  done

  echo "allow counter for ${_operation} did not increase (before=${_before}, now=${_now:-0})" >&2
  nscell daemon gate status >&2 || true
  return 1
}

__assert_xattr_trusted_overlay_audits() {
  local _setxattr_before="$1"
  local _getxattr_before="$2"

  __assert_allow_counter_incremented setxattr "$_setxattr_before"
  __assert_allow_counter_incremented getxattr "$_getxattr_before"
}

__assert_no_bpf_host_audit() {
  local _log_start="$1"
  local _marker="$2"
  local _log

  sleep 0.5
  _log="$(tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null || true)"
  if awk \
    -v _marker="name=${_marker}" \
    'index($0, "BPF LSM gate audit event") && index($0, _marker) { found = 1 }
		 END { exit !found }' <<<"$_log"; then
    echo "host xattr operation unexpectedly produced BPF LSM gate audit for ${_marker}" >&2
    grep -F "name=${_marker}" <<<"$_log" >&2 || true
    exit 1
  fi
}

__assert_no_bpf_kernel_interface_host_audit() {
  local _log_start="$1"
  local _log

  sleep 0.5
  _log="$(tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null || true)"
  if awk \
    'index($0, "BPF LSM gate audit event") &&
		 (index($0, "operation=file_open") || index($0, "operation=inode_permission")) &&
		 index($0, "reason=kernel-interface") { found = 1 }
		 END { exit !found }' <<<"$_log"; then
    echo "host kernel-interface access unexpectedly produced BPF LSM gate audit" >&2
    grep -E 'BPF LSM gate audit event|operation=(file_open|inode_permission)|kernel-interface' <<<"$_log" >&2 || true
    exit 1
  fi
}

__check_host_bpf_gate_exemption() {
  local _log_start

  __log "checking non-NSCell host process BPF gate exemption"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  python3 - <<'PY'
import os
import shutil

base = f"/tmp/nscell-ci-host-gate-exemption-{os.getpid()}"
path = os.path.join(base, "target")
name = b"user.nscell_ci_host_exempt"
value = b"host"

try:
    os.makedirs(base, exist_ok=True)
    with open(path, "wb") as f:
        f.write(b"data")
    os.setxattr(path, name, value)
    got = os.getxattr(path, name)
    if got != value:
        raise RuntimeError(f"host xattr value {got!r}, want {value!r}")
    os.removexattr(path, name)
finally:
    shutil.rmtree(base, ignore_errors=True)

print("host-bpf-gate-exemption-ok")
PY
  __assert_no_bpf_host_audit "$_log_start" user.nscell_ci_host_exempt
}

__check_host_kernel_interface_gate_exemption() {
  local _log_start

  __log "checking non-NSCell host kernel-interface gate exemption"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  python3 - <<'PY'
import os

for path in (
    "/sys/kernel/security/lsm",
    "/sys/kernel/debug",
    "/sys/kernel/tracing",
    "/sys/kernel/config",
):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC)
    except OSError:
        continue
    else:
        os.close(fd)

print("host-kernel-interface-gate-exemption-ok")
PY
  __assert_no_bpf_kernel_interface_host_audit "$_log_start"
}

__check_host_task_gate_exemption() {
  local _log_start _host_pid

  __log "checking non-NSCell host task gate exemption"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  sleep 3600 &
  _host_pid="$!"
  __cleanup() {
    kill "$_host_pid" 2>/dev/null || true
    wait "$_host_pid" 2>/dev/null || true
  }
  kill -0 "$_host_pid"
  __assert_no_bpf_task_audit "$_log_start"
  __cleanup
}

__unload_xt_comment() {
  if lsmod | grep -q '^xt_comment '; then
    sudo modprobe -r xt_comment
  fi
  if lsmod | grep -q '^xt_comment '; then
    echo "cannot isolate xt_comment module state for module autoload policy" >&2
    exit 1
  fi
}

__unload_veth() {
  if lsmod | grep -q '^veth '; then
    sudo modprobe -r veth
  fi
  if lsmod | grep -q '^veth '; then
    echo "cannot isolate veth module state for module autoload policy" >&2
    exit 1
  fi
}

__unload_unix_diag() {
  if lsmod | grep -q '^unix_diag '; then
    sudo modprobe -r unix_diag
  fi
  if lsmod | grep -q '^unix_diag '; then
    echo "cannot isolate unix_diag module state for module autoload policy" >&2
    exit 1
  fi
}

__unload_netlink_diag() {
  if lsmod | grep -q '^netlink_diag '; then
    sudo modprobe -r netlink_diag
  fi
  if lsmod | grep -q '^netlink_diag '; then
    echo "cannot isolate netlink_diag module state for module autoload policy" >&2
    exit 1
  fi
}

__check_module_autoload_policy() (
  local _name="${_container_security_policy_name}-module"
  local _log_start

  __cleanup() {
    docker rm -f "$_name" >/dev/null 2>&1 || true
    sudo modprobe -r xt_comment >/dev/null 2>&1 || true
    sudo modprobe -r veth >/dev/null 2>&1 || true
    sudo modprobe -r unix_diag >/dev/null 2>&1 || true
    sudo modprobe -r netlink_diag >/dev/null 2>&1 || true
  }
  trap __cleanup EXIT

  __log "checking module autoload deny policy"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  timeout 120 docker run --rm --runtime nscell "$_container_security_policy_image" \
    nscell-ci-container-security-policy-probe module-autoload-deny
  __assert_bpf_module_audit "$_log_start" deny net-pf-5
  __assert_bpf_module_audit "$_log_start" deny net-pf-30
  if lsmod | grep -Eq '^(appletalk|psnap|tipc) '; then
    echo "denied module autoload unexpectedly loaded a host module" >&2
    lsmod | grep -E '^(appletalk|psnap|tipc) ' >&2
    exit 1
  fi

  __unload_xt_comment
  __log "checking ipt_comment module autoload allowlist"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  timeout 120 docker run --rm --runtime nscell "$_container_security_policy_image" \
    iptables -w 5 -A OUTPUT -m comment --comment nscell-ci -j ACCEPT
  __assert_bpf_module_audit "$_log_start" allow ipt_comment
  lsmod | grep -q '^xt_comment '
  __unload_xt_comment

  __log "checking ip6t_comment module autoload allowlist"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  timeout 120 docker run --rm --runtime nscell "$_container_security_policy_image" \
    ip6tables -w 5 -A OUTPUT -m comment --comment nscell-ci -j ACCEPT
  __assert_bpf_module_audit "$_log_start" allow ip6t_comment
  lsmod | grep -q '^xt_comment '

  __unload_veth
  __log "checking rtnl-link-veth module autoload allowlist"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  timeout 120 docker run --rm --network none --runtime nscell "$_container_security_policy_image" \
    nscell-ci-container-security-policy-probe veth-module-autoload-allow
  __assert_bpf_module_audit "$_log_start" allow rtnl-link-veth
  lsmod | grep -q '^veth '

  __unload_unix_diag
  __log "checking net-pf-16-proto-4-type-1 (unix_diag) module autoload allowlist"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  timeout 120 docker run --rm --network none --runtime nscell "$_container_security_policy_image" \
    nscell-ci-container-security-policy-probe unix-diag-module-autoload-allow
  __assert_bpf_module_audit "$_log_start" allow net-pf-16-proto-4-type-1
  lsmod | grep -q '^unix_diag '

  __unload_netlink_diag
  __log "checking net-pf-16-proto-4-type-16 (netlink_diag) same-prefix deny"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  timeout 120 docker run --rm --network none --runtime nscell "$_container_security_policy_image" \
    nscell-ci-container-security-policy-probe netlink-diag-module-autoload-deny
  __assert_bpf_module_audit "$_log_start" deny net-pf-16-proto-4-type-16
  if lsmod | grep -q '^netlink_diag '; then
    echo "denied same-prefix module autoload unexpectedly loaded netlink_diag" >&2
    exit 1
  fi

  __cleanup
  trap - EXIT
  echo "module-autoload-policy-ok"
)

__audit_mount_deny_counter() {
  __metrics_scrape |
    awk '/^nscell_bpf_gate_audit_events_total\{/ &&
      index($0, "operation=\"mount\"") &&
      index($0, "decision=\"deny\"") &&
      index($0, "reason=\"policy\"") { print $NF }'
}

__check_audit_log_sampling() {
  local _log_start _line_growth _deadline _log _before _after _recent_count

  __log "checking bounded audit log sampling"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  _before="$(__audit_mount_deny_counter)"
  [[ "${_before}" =~ ^[0-9]+$ ]] || _before=0
  timeout 120 docker run --rm --runtime nscell "$_container_security_policy_image" \
    nscell-ci-container-security-policy-probe audit-log-flood

  _deadline=$((SECONDS + 15))
  while ((SECONDS <= _deadline)); do
    _log="$(tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null || true)"
    if grep -q 'audit_sampled=true' <<<"$_log" &&
      grep -q 'BPF LSM gate audit events suppressed' <<<"$_log"; then
      break
    fi
    sleep 0.5
  done
  if ((SECONDS > _deadline)); then
    echo "audit log sampling did not retain samples and a summary" >&2
    grep -E 'BPF LSM gate audit|audit_sampled|suppressed' <<<"$_log" >&2 || true
    exit 1
  fi

  _after="$(__audit_mount_deny_counter)"
  [[ "${_after}" =~ ^[0-9]+$ ]] || _after=0
  if ((_after - _before != 1000)); then
    echo "audit counter delta = $((_after - _before)), want 1000" >&2
    exit 1
  fi
  _recent_count="$(nscell daemon gate status | jq '.recentAuditEvents | length')"
  if [[ "${_recent_count}" != 32 ]]; then
    echo "recent audit event count = ${_recent_count}, want 32" >&2
    exit 1
  fi
  _line_growth=$(($(wc -l <"$_daemon_log") - _log_start))
  if ((_line_growth > 120)); then
    echo "audit flood log line growth = ${_line_growth}, want <= 120" >&2
    exit 1
  fi
  echo "audit-log-sampling-ok lines=${_line_growth} counter_delta=$((_after - _before))"
}

__virtfs_container_metric() {
  local _metric="$1"
  __metrics_scrape |
    awk -v _metric="^${_metric}\\{container_hash=" '$0 ~ _metric { print $NF; exit }'
}

__check_virtfs_request_accounting() {
  local _name="$1"
  local _requests_before _requests_after _duration_before _duration_after
  local _cpu_before _cpu_after _active

  __log "checking per-container VirtFS request accounting for ${_name}"
  _requests_before="$(__virtfs_container_metric nscell_virtfs_fuse_container_requests_total)"
  _duration_before="$(__virtfs_container_metric nscell_virtfs_fuse_container_request_duration_seconds_total)"
  _cpu_before="$(__virtfs_container_metric nscell_virtfs_fuse_container_attributed_cpu_seconds_total)"
  [[ "${_requests_before}" =~ ^[0-9]+$ ]] || _requests_before=0
  [[ "${_duration_before}" =~ ^[0-9]+([.][0-9]+)?$ ]] || _duration_before=0
  [[ "${_cpu_before}" =~ ^[0-9]+([.][0-9]+)?$ ]] || _cpu_before=0

  timeout 120 docker exec "$_name" python -c \
    'for _ in range(500): open("/proc/meminfo", "rb").read()' >/dev/null

  _requests_after="$(__virtfs_container_metric nscell_virtfs_fuse_container_requests_total)"
  _duration_after="$(__virtfs_container_metric nscell_virtfs_fuse_container_request_duration_seconds_total)"
  _cpu_after="$(__virtfs_container_metric nscell_virtfs_fuse_container_attributed_cpu_seconds_total)"
  _active="$(__virtfs_container_metric nscell_virtfs_fuse_container_active_requests)"
  if ! [[ "${_requests_after}" =~ ^[0-9]+$ ]] ||
    ! [[ "${_duration_after}" =~ ^[0-9]+([.][0-9]+)?$ ]] ||
    ! [[ "${_cpu_after}" =~ ^[0-9]+([.][0-9]+)?$ ]] ||
    [[ "${_active}" != 0 ]]; then
    echo "per-container VirtFS metrics are missing or still active: requests=${_requests_after:-} duration=${_duration_after:-} cpu=${_cpu_after:-} active=${_active:-}" >&2
    exit 1
  fi
  if ((_requests_after - _requests_before < 500)); then
    echo "per-container VirtFS request delta = $((_requests_after - _requests_before)), want at least 500" >&2
    exit 1
  fi
  if awk -v before="${_duration_before}" -v after="${_duration_after}" 'BEGIN { exit !(after > before) }'; then
    :
  else
    echo "per-container VirtFS serving duration did not increase" >&2
    exit 1
  fi
  if awk -v before="${_cpu_before}" -v after="${_cpu_after}" 'BEGIN { exit !(after > before) }'; then
    :
  else
    echo "per-container VirtFS attributed CPU did not increase" >&2
    exit 1
  fi
  echo "virtfs-request-accounting-ok requests=$((_requests_after - _requests_before))"
}

__check_host_target_task_gate() (
  local _name="${_container_security_policy_name}-host-target"
  local _source_cgroup _log_start
  local _host_pid=""

  __cleanup() {
    if [[ -n "$_host_pid" ]]; then
      kill "$_host_pid" 2>/dev/null || true
      wait "$_host_pid" 2>/dev/null || true
    fi
    docker rm -f "$_name" >/dev/null 2>&1 || true
  }
  trap __cleanup EXIT

  __log "checking NSCell container task gate against host target"
  docker rm -f "$_name" >/dev/null 2>&1 || true
  docker run -d \
    --name "$_name" \
    --hostname "$_name" \
    --runtime nscell \
    --cgroupns=private \
    --cap-add SYS_PTRACE \
    --cap-add KILL \
    "$_container_security_policy_image" >/dev/null
  _source_cgroup="$(__container_cgroup_path "$_name")"
  sleep 3600 &
  _host_pid="$!"

  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  __expect_task_op_denied "$_source_cgroup" "$_host_pid" signal
  __assert_bpf_task_audit "$_log_start" signal host-target
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  __expect_task_op_denied "$_source_cgroup" "$_host_pid" ptrace
  __assert_bpf_task_audit "$_log_start" ptrace host-target
  __cleanup
  trap - EXIT
)

__check_cross_container_task_gate() (
  local _name_a="${_container_security_policy_name}-task-a"
  local _name_b="${_container_security_policy_name}-task-b"
  local _source_cgroup _target_cgroup _log_start
  local _target_pid=""

  __cleanup() {
    if [[ -n "$_target_pid" ]]; then
      kill "$_target_pid" 2>/dev/null || true
      wait "$_target_pid" 2>/dev/null || true
    fi
    docker rm -f "$_name_a" "$_name_b" >/dev/null 2>&1 || true
  }
  trap __cleanup EXIT

  __log "checking NSCell cross-container task gate"
  docker rm -f "$_name_a" "$_name_b" >/dev/null 2>&1 || true
  for _name in "$_name_a" "$_name_b"; do
    docker run -d \
      --name "$_name" \
      --hostname "$_name" \
      --runtime nscell \
      --cgroupns=private \
      --cap-add SYS_PTRACE \
      --cap-add KILL \
      "$_container_security_policy_image" >/dev/null
  done
  _source_cgroup="$(__container_cgroup_path "$_name_a")"
  _target_cgroup="$(__container_cgroup_path "$_name_b")"
  _target_pid="$(__spawn_task_target_in_cgroup "$_target_cgroup" true)"

  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  __expect_task_op_denied "$_source_cgroup" "$_target_pid" signal
  __assert_bpf_task_audit "$_log_start" signal cross-container
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  __expect_task_op_denied "$_source_cgroup" "$_target_pid" ptrace
  __assert_bpf_task_audit "$_log_start" ptrace cross-container
  __cleanup
  trap - EXIT
)

__check_proc_sys() {
  local _name="$1"
  local _host_global_deny_sysctls _real_namespaced_sysctls

  __log "checking proc sys security policy for ${_name}"
  _host_global_deny_sysctls="$(nscell daemon policy sysctl-list --kind host-global-deny | tr '\n' ' ')"
  _real_namespaced_sysctls="$(nscell daemon policy sysctl-list --kind real-namespaced | tr '\n' ' ')"
  docker exec \
    -e "host_global_deny_sysctls=${_host_global_deny_sysctls}" \
    -e "real_namespaced_sysctls=${_real_namespaced_sysctls}" \
    "$_name" nscell-ci-container-security-policy-probe proc-sys-policy
}

__check_host_fingerprint() {
  local _name="$1" _host_boot_id _host_product_uuid _host_block_link _host_block_device

  __log "checking host fingerprint minimization for ${_name}"
  _host_boot_id="$(cat /proc/sys/kernel/random/boot_id)"
  _host_product_uuid="$(cat /sys/devices/virtual/dmi/id/product_uuid 2>/dev/null || printf '%s\n' '')"
  _host_block_link="$(find /sys/class/block -mindepth 1 -maxdepth 1 -type l | head -1 || true)"
  _host_block_device=""
  if [[ -n "$_host_block_link" ]]; then
    _host_block_device="$(readlink -f "$_host_block_link")"
  fi
  docker exec \
    -e "CI_HOST_BOOT_ID=${_host_boot_id}" \
    -e "CI_HOST_PRODUCT_UUID=${_host_product_uuid}" \
    -e "CI_HOST_BLOCK_DEVICE=${_host_block_device}" \
    "$_name" nscell-ci-container-security-policy-probe host-fingerprint-policy
}

__run_system_container() {
  local _name="${_container_security_policy_name}-system"
  local _log_start _probe_output _setxattr_before _getxattr_before

  docker rm -f "$_name" >/dev/null 2>&1 || true
  docker run -d \
    --name "$_name" \
    --hostname "$_name" \
    --runtime nscell \
    --cgroupns=private \
    --cap-add SYS_ADMIN \
    "$_container_security_policy_image" >/dev/null

  __log "checking process identity and namespace isolation in ${_name}"
  __check_process_identity_isolation "$_name"
  __log "checking merged seccomp filter shape in ${_name}"
  __run_probe "$_name" seccomp-filter-shape
  __check_devices "$_name"
  __log "checking host control-plane isolation in ${_name}"
  __run_probe "$_name" control-plane-isolation
  __log "checking cgroup subtree delegation in ${_name}"
  __run_probe "$_name" cgroup-delegation
  __log "checking privileged resource negative policy in ${_name}"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  __run_probe "$_name" privileged-resource-negative-policy
  __assert_unsafe_mount_audits "$_log_start"
  __log "checking kernel interface file policy in ${_name}"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  _probe_output="$(__run_probe "$_name" kernel-interface-file-policy)"
  printf '%s\n' "$_probe_output"
  __assert_kernel_interface_audits "$_log_start" "$_probe_output"
  __log "checking cgroup subtree mount policy in ${_name}"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  __run_probe "$_name" cgroup-subtree-mount-policy
  __assert_unsafe_mount_audits "$_log_start"
  __log "checking cgroup subtree kernel interface file policy in ${_name}"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  _probe_output="$(__run_probe "$_name" cgroup-subtree-kernel-interface-file-policy)"
  printf '%s\n' "$_probe_output"
  __assert_kernel_interface_audits "$_log_start" "$_probe_output"
  __log "checking xattr negative policy in ${_name}"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  __run_probe "$_name" xattr-negative-policy
  __assert_xattr_negative_audits "$_log_start"
  __log "checking SELinux xattr label policy in ${_name}"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  __run_probe "$_name" xattr-selinux-label-policy
  __assert_xattr_selinux_label_audits "$_log_start"
  __log "checking trusted overlay xattr policy in ${_name}"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"
  _setxattr_before="$(__allow_counter setxattr || printf '0')"
  _getxattr_before="$(__allow_counter getxattr || printf '0')"
  __run_probe "$_name" xattr-trusted-overlay-policy
  __assert_xattr_trusted_overlay_audits "$_setxattr_before" "$_getxattr_before"
  __log "checking Linux 6.13 *xattrat mediation in ${_name}"
  __run_probe "$_name" xattrat-mediation
  __check_proc_sys "$_name"
  __check_host_fingerprint "$_name"
  __log "checking sys module security policy for ${_name}"
  __run_probe "$_name" sys-module-policy
  __check_virtfs_request_accounting "$_name"
}

__check_kernel_view_bind_admission() {
  local _work_dir _log_start _status _log_file _label _mount _case
  local _name_prefix="${_container_security_policy_name}-kernel-view"

  __log "checking host kernel-view bind admission"
  _work_dir="${_test_root}/kernel-view-bind"
  install -d -m 0755 "${_work_dir}/data"
  printf 'positive-control\n' >"${_work_dir}/data/marker"
  _log_start="$(wc -l <"$_daemon_log" 2>/dev/null || printf '0\n')"

  # `-v /proc:/host:ro` (and the /sys variant) is the classic privileged-container
  # escape recipe: NSCell must refuse it by policy, not inside the ID-map step.
  for _case in "proc:/proc:/host:ro" "sys:/sys:/hostsys:ro"; do
    _label="${_case%%:*}"
    _mount="${_case#*:}"
    _log_file="${_log_root}/kernel-view-bind-${_label}.log"
    docker rm -f "${_name_prefix}-${_label}" >/dev/null 2>&1 || true
    set +e
    timeout 120 docker run --name "${_name_prefix}-${_label}" --runtime nscell \
      -v "$_mount" "$_container_security_policy_image" /bin/sleep 1 >"$_log_file" 2>&1
    _status="$?"
    set -e
    if ((_status == 0)); then
      echo "binding the host ${_label} was allowed: ${_mount}" >&2
      exit 1
    fi
    if ! grep -q "nscell-managed kernel view" "$_log_file"; then
      echo "host ${_label} bind was refused without the policy reason: ${_mount}" >&2
      cat "$_log_file" >&2
      exit 1
    fi
    if grep -qE "open_tree_attr|ID-map mount on host" "$_log_file"; then
      echo "host ${_label} bind reached the ID-map step: ${_mount}" >&2
      cat "$_log_file" >&2
      exit 1
    fi
    docker rm -f "${_name_prefix}-${_label}" >/dev/null 2>&1 || true
  done

  # A host tree that contains procfs/sysfs cannot be ID-mapped recursively; the
  # refusal has to name that mount instead of the source's own filesystem.
  _log_file="${_log_root}/kernel-view-bind-tree.log"
  docker rm -f "${_name_prefix}-tree" >/dev/null 2>&1 || true
  set +e
  timeout 120 docker run --name "${_name_prefix}-tree" --runtime nscell \
    -v /:/host:ro "$_container_security_policy_image" /bin/sleep 1 >"$_log_file" 2>&1
  _status="$?"
  set -e
  if ((_status == 0)); then
    echo "binding the host root filesystem was allowed" >&2
    exit 1
  fi
  if ! grep -qE "cannot be ID-mapped: /(proc|sys) is a (procfs|sysfs) mount" "$_log_file"; then
    echo "host root bind was refused without naming the blocking mount" >&2
    cat "$_log_file" >&2
    exit 1
  fi
  docker rm -f "${_name_prefix}-tree" >/dev/null 2>&1 || true

  # Positive control: an ordinary host directory bind still works, the
  # container's own /proc stays container-local (its pid namespace is not the
  # host's), and binding /proc inside the container is still denied by the mount
  # policy.
  local _host_pidns
  _host_pidns="$(readlink /proc/1/ns/pid)"
  timeout 120 docker run --rm --runtime nscell -e CI_HOST_PID_NS="${_host_pidns}" \
    -v "${_work_dir}/data:/data:ro" \
    "$_container_security_policy_image" sh -c '
			cat /data/marker
			mkdir -p /tmp/proc-bind
			if mount --bind /proc /tmp/proc-bind 2>/dev/null; then
				echo "container bind of /proc unexpectedly succeeded" >&2
				exit 1
			fi
			if [ "$(readlink /proc/1/ns/pid)" = "${CI_HOST_PID_NS}" ]; then
				echo "/proc/1 lives in the host pid namespace" >&2
				exit 1
			fi
			if [ "$(readlink /proc/1/ns/pid)" != "$(readlink /proc/self/ns/pid)" ]; then
				echo "/proc/1 is not this container init" >&2
				exit 1
			fi
			echo kernel-view-bind-positive-ok
		'

  # A bind whose *target* is /sys/fs/cgroup comes from docker itself when an
  # image declares `VOLUME /sys/fs/cgroup` (systemd images). NSCell replaces the
  # destination with its own cgroup view, so the container must start and see
  # cgroup2 there.
  install -d -m 0755 "${_work_dir}/cgroup"
  timeout 120 docker run --rm --runtime nscell -v "${_work_dir}/cgroup:/sys/fs/cgroup" \
    "$_container_security_policy_image" sh -c '
			grep " /sys/fs/cgroup " /proc/self/mountinfo >/dev/null ||
				{ echo "/sys/fs/cgroup is not mounted" >&2; exit 1; }
			grep " /sys/fs/cgroup " /proc/self/mountinfo | grep -q " - cgroup2 " ||
				{ echo "/sys/fs/cgroup is not the nscell cgroup2 view" >&2; exit 1; }
			echo kernel-view-cgroup-target-ok
		'

  if tail -n +"$((_log_start + 1))" "$_daemon_log" 2>/dev/null | grep -q "ID-map mount on host"; then
    echo "host bind admission produced an ID-map failure in the daemon log" >&2
    exit 1
  fi

  echo "kernel-view-bind-admission-ok"
}

__main() {
  if [[ "${1:-}" == "cleanup" ]]; then
    __require_cmd docker
    __remove_oci_container "$_oci_runtime_root" "$_identity_id"
    __remove_oci_bundle "$_identity_bundle"
    docker rm -f "$_identity_export_name" >/dev/null 2>&1 || true
    docker rm -f \
      "${_container_security_policy_name}-system" \
      "${_container_security_policy_name}-host-target" \
      "${_container_security_policy_name}-task-a" \
      "${_container_security_policy_name}-task-b" \
      "${_container_security_policy_name}-kernel-view-proc" \
      "${_container_security_policy_name}-kernel-view-sys" \
      "${_container_security_policy_name}-kernel-view-tree" >/dev/null 2>&1 || true
    return
  fi

  __require_cmd docker
  __require_cmd jq
  __assert_nscell_ready
  __init_ci_dirs
  __build_ci_image "$_container_security_policy_image" "$_workload_path" --build-arg "BASE_IMAGE=${_container_security_policy_base_image}"

  __require_bpf_lsm
  __check_host_root_mapping_rejected
  __check_kernel_view_bind_admission
  __check_host_bpf_gate_exemption
  __check_host_kernel_interface_gate_exemption
  __check_host_task_gate_exemption
  __check_module_autoload_policy
  __check_audit_log_sampling
  __run_system_container
  __check_host_target_task_gate
  __check_cross_container_task_gate

  __assert_nscell_ready
  echo "container-security-policy-validation-ok"
}

__main "$@"
