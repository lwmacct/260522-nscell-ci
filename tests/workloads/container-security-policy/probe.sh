#!/bin/sh
set -eu

__check_cgroup() {
	if ! awk '$5 == "/sys/fs/cgroup" {
		for (i = 1; i <= NF; i++) {
			if ($i == "-" && $(i + 1) == "cgroup2" && $4 == "/" && $6 ~ /(^|,)rw(,|$)/) {
				found = 1
			}
		}
	} END { exit !found }' /proc/self/mountinfo; then
		echo "/sys/fs/cgroup is not a rw cgroup2 mount rooted at the cgroup namespace root" >&2
		exit 1
	fi
	_cg_path="$(awk -F: '$1 == "0" { print $3; exit }' /proc/self/cgroup)"
	case "$_cg_path" in
		*docker*|*containerd*|*kubepods*|*system.slice*)
			echo "/proc/self/cgroup leaked host cgroup path: $_cg_path" >&2
			exit 1
			;;
	esac
	[ -d /sys/fs/cgroup/init.scope ]
	_test_cg="/sys/fs/cgroup/nscell-ci-delegation-$$"
	trap 'rmdir "$_test_cg" 2>/dev/null || true' EXIT
	mkdir "$_test_cg"
	[ -d "$_test_cg" ]
	rmdir "$_test_cg"
	echo "cgroup-subtree-ok"
}

__check_resources() {
	_base="/tmp/nscell-ci-resource-negative-$$"
	trap 'umount "$_base"/unsafe-* "$_base/cgroup-rw" "$_base/cgroup-root-bind" "$_base/device-outside-dev" "$_base/netns/not-net" 2>/dev/null || true; rm -rf "$_base"' EXIT
	mkdir -p "$_base/cgroup-rw" "$_base/cgroup-root-bind" "$_base/netns"
	: >"$_base/device-outside-dev"
	: >"$_base/netns/not-net"

	for _fs in securityfs debugfs tracefs configfs; do
		_target="$_base/unsafe-$_fs"
		mkdir -p "$_target"
		__check_unsafe_mount "$_fs" "$_target"
	done

	if mount -t cgroup2 cgroup "$_base/cgroup-rw" 2>"$_base/cgroup-rw.err"; then
		echo "writable cgroup2 mount unexpectedly succeeded" >&2
		exit 1
	fi

	if mount --bind /sys/fs/cgroup "$_base/cgroup-root-bind" 2>"$_base/cgroup-root-bind.err"; then
		echo "host cgroup root bind unexpectedly succeeded" >&2
		exit 1
	fi

	# A device node is not a general bind source. The one shape the own-world rule
	# keeps is an entry of this container's own /dev handed to an entry of a /dev
	# directory of a container it creates, which is what a runtime does with a tty
	# slave or a --device entry; a path elsewhere in this container's world is not
	# that hand-off and stays refused.
	if mount --bind /dev/null "$_base/device-outside-dev" 2>"$_base/device.err"; then
		echo "invalid device bind unexpectedly succeeded" >&2
		exit 1
	fi

	if mount --bind /proc/self/ns/mnt "$_base/netns/not-net" 2>"$_base/netns.err"; then
		echo "non-netns namespace bind unexpectedly succeeded" >&2
		exit 1
	fi

	echo "resource-negative-policy-ok"
}

__check_cgroup_subtree_mount_policy() {
	_base="/tmp/nscell-ci-cgroup-subtree-$$"
	_leaf="/sys/fs/cgroup/nscell-ci-bpf-subtree-$$"
	trap 'printf "%s\n" "$$" >/sys/fs/cgroup/cgroup.procs 2>/dev/null || true; umount "$_base"/unsafe-* 2>/dev/null || true; rmdir "$_leaf" 2>/dev/null || true; rm -rf "$_base"' EXIT
	mkdir -p "$_base" "$_leaf"
	printf '%s\n' "$$" >"$_leaf/cgroup.procs"

	for _fs in securityfs debugfs tracefs configfs; do
		_target="$_base/unsafe-$_fs"
		mkdir -p "$_target"
		__check_unsafe_mount "$_fs" "$_target"
	done

	echo "cgroup-subtree-mount-policy-ok"
}

__check_unsafe_mount() {
	python3 - "$1" "$2" <<'PY'
import ctypes
import errno
import sys

fs_type, target = sys.argv[1:]
libc = ctypes.CDLL(None, use_errno=True)
libc.mount.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_ulong, ctypes.c_void_p]
libc.mount.restype = ctypes.c_int
ctypes.set_errno(0)
result = libc.mount(fs_type.encode(), target.encode(), fs_type.encode(), 0, None)
error = ctypes.get_errno()
if result != -1 or error != errno.EPERM:
    raise SystemExit(f"{fs_type} mount: result={result} errno={error}, want EPERM")
PY
}

__check_device_policy() {
	python3 - <<'PY'
import errno
import os
import stat

def unlink_quiet(path):
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass

pid = os.getpid()
allowed_path = f"/tmp/nscell-ci-device-allowed-{pid}"
denied_path = f"/tmp/nscell-ci-device-denied-{pid}"
for path in (allowed_path, denied_path):
    unlink_quiet(path)

try:
    try:
        os.mknod(allowed_path, stat.S_IFCHR | 0o600, os.makedev(1, 3))
        fd = os.open(allowed_path, os.O_RDWR | os.O_CLOEXEC)
        os.close(fd)
    except OSError as exc:
        raise SystemExit(f"allowed character device 1:3 failed: {exc}")

    try:
        os.mknod(denied_path, stat.S_IFCHR | 0o600, os.makedev(1, 11))
    except OSError as exc:
        if exc.errno != errno.EPERM:
            raise SystemExit(f"disallowed character device 1:11 mknod: {exc}, want EPERM")
    else:
        try:
            fd = os.open(denied_path, os.O_RDONLY | os.O_CLOEXEC)
        except OSError as exc:
            if exc.errno != errno.EPERM:
                raise SystemExit(f"disallowed character device 1:11 open: {exc}, want EPERM")
        else:
            os.close(fd)
            raise SystemExit("disallowed character device 1:11 was accessible")

    print("device-cgroup-policy-ok allowed=char:1:3 denied=char:1:11")
finally:
    for path in (allowed_path, denied_path):
        unlink_quiet(path)
PY
}

__expect_eperm_path() {
	_path="$1"
	_marker="$2"
	_status=0
	set +e
	python3 - "$_path" <<'PY'
import errno
import os
import sys

path = sys.argv[1]
flags = os.O_RDONLY | os.O_CLOEXEC
if os.path.basename(path) == "sysrq-trigger":
    flags = os.O_WRONLY | os.O_CLOEXEC
try:
    fd = os.open(path, flags)
except OSError as exc:
    if exc.errno == errno.ENOENT:
        sys.exit(10)
    if exc.errno == errno.EPERM:
        sys.exit(0)
    print(f"{path}: errno {exc.errno}, want EPERM", file=sys.stderr)
    sys.exit(1)
else:
    os.close(fd)
    print(f"{path}: access unexpectedly succeeded", file=sys.stderr)
    sys.exit(2)
PY
	_status="$?"
	set -e
	if [ "$_status" -eq 0 ]; then
		echo "kernel-interface-denied $_marker"
		return 0
	fi
	if [ "$_status" -eq 10 ]; then
		return 0
	fi
	exit "$_status"
}

__check_kernel_interface_files() {
	__expect_eperm_path /sys/kernel/security/lsm lsm
	awk '
		{
			sep = 0
			for (i = 1; i <= NF; i++) {
				if ($i == "-") {
					sep = i
					break
				}
			}
			if (!sep) {
				next
			}
			fstype = $(sep + 1)
			if (fstype == "securityfs" || fstype == "debugfs" || fstype == "tracefs" || fstype == "configfs") {
				print fstype " " $5
			}
		}
	' /proc/self/mountinfo | while read -r _fs _path; do
		__expect_eperm_path "$_path" "$_fs"
	done
	echo "kernel-interface-file-policy-ok"
}

__check_cgroup_subtree_kernel_interface_files() {
	_leaf="/sys/fs/cgroup/nscell-ci-bpf-file-subtree-$$"
	trap 'printf "%s\n" "$$" >/sys/fs/cgroup/cgroup.procs 2>/dev/null || true; rmdir "$_leaf" 2>/dev/null || true' EXIT
	mkdir -p "$_leaf"
	printf '%s\n' "$$" >"$_leaf/cgroup.procs"
	__check_kernel_interface_files
	echo "cgroup-subtree-kernel-interface-file-policy-ok"
}

__check_xattrat_mediation() {
	python3 - <<'PY'
import ctypes
import errno
import os
import shutil
import sys

libc = ctypes.CDLL(None, use_errno=True)

SYS_SETXATTRAT = 463
SYS_GETXATTRAT = 464
SYS_LISTXATTRAT = 465
SYS_REMOVEXATTRAT = 466
AT_EMPTY_PATH = 0x1000
XATTR_ARGS_SIZE = 16

if os.uname().machine != "x86_64":
	raise SystemExit(f"xattrat mediation probe requires x86_64, got {os.uname().machine}")


class XattrArgs(ctypes.Structure):
	_fields_ = [
		("value", ctypes.c_uint64),
		("size", ctypes.c_uint32),
		("flags", ctypes.c_uint32),
	]


base = f"/var/lib/docker/overlay2/nscell-ci-xattrat-{os.getpid()}"
diff = os.path.join(base, "diff")
name = b"trusted.overlay.origin"
denied = b"user.nscell_ci_xattrat_denied"
value = b"xattrat"


def syscall(number, *args):
	ctypes.set_errno(0)
	result = libc.syscall(ctypes.c_long(number), *args)
	if result == -1:
		error = ctypes.get_errno()
		raise OSError(error, os.strerror(error))
	return result


def at_flags(path):
	return ctypes.c_uint(AT_EMPTY_PATH if path == b"" else 0)


def setxattrat(dirfd, path, attr, data):
	buf = ctypes.create_string_buffer(data)
	args = XattrArgs(ctypes.cast(buf, ctypes.c_void_p).value, len(data), 0)
	return syscall(
		SYS_SETXATTRAT,
		ctypes.c_int(dirfd),
		path,
		at_flags(path),
		attr,
		ctypes.byref(args),
		ctypes.c_size_t(XATTR_ARGS_SIZE),
	)


def getxattrat(dirfd, path, attr, size):
	buf = ctypes.create_string_buffer(size)
	args = XattrArgs(ctypes.cast(buf, ctypes.c_void_p).value, size, 0)
	n = syscall(
		SYS_GETXATTRAT,
		ctypes.c_int(dirfd),
		path,
		at_flags(path),
		attr,
		ctypes.byref(args),
		ctypes.c_size_t(XATTR_ARGS_SIZE),
	)
	return buf.raw[:n]


def listxattrat(dirfd, path, size):
	buf = ctypes.create_string_buffer(size)
	n = syscall(
		SYS_LISTXATTRAT,
		ctypes.c_int(dirfd),
		path,
		at_flags(path),
		buf,
		ctypes.c_size_t(size),
	)
	return buf.raw[:n]


def removexattrat(dirfd, path, attr):
	return syscall(
		SYS_REMOVEXATTRAT,
		ctypes.c_int(dirfd),
		path,
		at_flags(path),
		attr,
	)


try:
	os.makedirs(diff, exist_ok=True)
	fd = os.open(diff, os.O_RDONLY | os.O_CLOEXEC)
	try:
		# Trusted overlay xattrs are mediated through the nsagent worker's
		# *xattrat replay, both as a path and as an AT_EMPTY_PATH descriptor.
		setxattrat(-100, diff.encode(), name, value)
		if getxattrat(-100, diff.encode(), name, 64) != value:
			raise SystemExit("getxattrat(path) did not return the value setxattrat stored")
		setxattrat(fd, b"", name, b"fd")
		if getxattrat(fd, b"", name, 64) != b"fd":
			raise SystemExit("getxattrat(AT_EMPTY_PATH) did not return the fd-target value")
		names = listxattrat(fd, b"", 512)
		if name not in names:
			raise SystemExit(f"listxattrat(AT_EMPTY_PATH) omitted {name!r}: {names!r}")
		removexattrat(fd, b"", name)
		try:
			getxattrat(fd, b"", name, 64)
			raise SystemExit("getxattrat still returned the attribute after removexattrat")
		except OSError as exc:
			if exc.errno != errno.ENODATA:
				raise

		# A non-whitelisted name is answered with CONTINUE: the kernel runs the
		# *xattrat syscall natively under the BPF LSM hooks, which deny it with
		# EPERM. ENOSYS here would mean the mediator still swallows the family.
		for op, fn in (
			("setxattrat", lambda: setxattrat(-100, diff.encode(), denied, b"blocked")),
			("getxattrat", lambda: getxattrat(-100, diff.encode(), denied, 64)),
			("removexattrat", lambda: removexattrat(-100, diff.encode(), denied)),
		):
			try:
				fn()
			except OSError as exc:
				if exc.errno == errno.EPERM:
					continue
				raise SystemExit(f"{op} returned errno {exc.errno}, want EPERM")
			raise SystemExit(f"{op} unexpectedly succeeded for a non-whitelisted xattr")
	finally:
		os.close(fd)
finally:
	shutil.rmtree(base, ignore_errors=True)

print("xattrat-mediation-policy-ok")
PY
}

__check_xattr_negative_policy() {
	python3 - <<'PY'
import errno
import os
import sys

base = f"/tmp/nscell-ci-xattr-negative-{os.getpid()}"
path = os.path.join(base, "target")
name = b"user.nscell_ci_denied"

os.makedirs(base, exist_ok=True)
with open(path, "wb") as f:
    f.write(b"data")

checks = (
    ("setxattr", lambda: os.setxattr(path, name, b"blocked")),
    ("getxattr", lambda: os.getxattr(path, name)),
    ("removexattr", lambda: os.removexattr(path, name)),
)
for op, fn in checks:
    try:
        fn()
    except OSError as exc:
        if exc.errno == errno.EPERM:
            continue
        print(f"{op} returned errno {exc.errno}, want EPERM", file=sys.stderr)
        raise
    raise RuntimeError(f"{op} unexpectedly succeeded for non-whitelisted xattr")

# Listing is what tools do before they read a name. NSCell mediates named
# operations (the checks above) but has to leave the listing to the kernel:
# turning it into EPERM breaks every caller that enumerates xattrs first
# (docker build's filesync sender is one), and the container only learns the
# names of its own objects. Reading any value still goes through the checks.
os.listxattr(path)

print("xattr-negative-policy-ok")
PY
}

__check_xattr_trusted_overlay_policy() {
	python3 - <<'PY'
import errno
import os
import shutil

base = f"/var/lib/docker/overlay2/nscell-ci-xattr-{os.getpid()}"
diff = os.path.join(base, "diff")
name = b"trusted.overlay.origin"
value = b"y"

try:
    os.makedirs(diff, exist_ok=True)
    try:
        os.setxattr(diff, name, value)
    except OSError as exc:
        if exc.errno == errno.EPERM:
            raise RuntimeError("trusted overlay xattr was denied by BPF policy") from exc
    try:
        os.getxattr(diff, name)
    except OSError as exc:
        if exc.errno == errno.EPERM:
            raise RuntimeError("trusted overlay xattr read was denied by BPF policy") from exc
    try:
        os.removexattr(diff, name)
    except OSError as exc:
        if exc.errno == errno.EPERM:
            raise RuntimeError("trusted overlay xattr removal was denied by BPF policy") from exc
finally:
    shutil.rmtree(base, ignore_errors=True)

print("xattr-trusted-overlay-policy-ok")
PY
}

__check_xattr_selinux_label_policy() {
	python3 - <<'PY'
import errno
import os
import sys

base = f"/tmp/nscell-ci-xattr-selinux-{os.getpid()}"
path = os.path.join(base, "target")
name = b"security.selinux"

os.makedirs(base, exist_ok=True)
with open(path, "wb") as f:
    f.write(b"data")

try:
    os.getxattr(path, name)
except OSError as exc:
    if exc.errno == errno.EPERM:
        raise SystemExit("security.selinux read was denied by BPF policy")
    # A filesystem without an SELinux label may return ENODATA or another
    # filesystem-specific error. The important contract is that NSCell does not
    # replace that result with EPERM.

for operation, malformed_name in (
    ("getxattr", b"security.selinuxx"),
    ("setxattr", name),
    ("removexattr", name),
):
    try:
        if operation == "getxattr":
            os.getxattr(path, malformed_name)
        elif operation == "setxattr":
            os.setxattr(path, malformed_name, b"label")
        else:
            os.removexattr(path, malformed_name)
    except OSError as exc:
        if exc.errno == errno.EPERM:
            continue
        print(f"{operation} returned errno {exc.errno}, want EPERM", file=sys.stderr)
        raise
    raise RuntimeError(f"{operation} unexpectedly succeeded for SELinux xattr policy")

print("xattr-selinux-label-policy-ok")
PY
}

__reject_write() {
	_path="$1"
	[ -e "$_path" ] || return 0
	if ! awk -v target="$_path" '$5 == target && $6 ~ /(^|,)ro($|,)/ { found = 1 } END { exit !found }' /proc/self/mountinfo; then
		echo "host-global sysctl deny path is not a readonly mount: $_path" >&2
		exit 1
	fi
	_value="$(cat "$_path" 2>/dev/null || true)"
	if sh -c 'printf "%s\n" "$1" > "$2"' sh "$_value" "$_path" 2>/tmp/nscell-sysctl-write.err; then
		echo "host-global sysctl write unexpectedly succeeded: $_path" >&2
		exit 1
	fi
}

__check_proc_sys() {
	if mount | grep -q "nscellfs on /proc/sys "; then
		echo "unexpected nscellfs mount on /proc/sys" >&2
		exit 1
	fi
	for _path in ${real_namespaced_sysctls:-}; do
		[ -e "$_path" ] || continue
		cat "$_path" >/dev/null
	done
	for _path in ${host_global_deny_sysctls:-}; do
		__reject_write "$_path"
	done
	echo "proc-sys-security-ok"
}

__check_sys_module() {
	python3 - <<'PY'
import errno
import os
import stat

path = "/sys/module/nf_conntrack/parameters/hashsize"
try:
    info = os.stat(path)
except OSError as exc:
    raise RuntimeError(f"conntrack hashsize view is unavailable: {exc}") from exc

mode = stat.S_IMODE(info.st_mode)
if mode != 0o444:
    raise RuntimeError(f"conntrack hashsize mode is {mode:#o}, want 0o444")
if not open(path, "rb").read().strip():
    raise RuntimeError("conntrack hashsize did not expose a readable value")
try:
    open(path, "r+b")
except OSError as exc:
    if exc.errno == errno.EPERM:
        print("sys-module-security-ok")
        raise SystemExit(0)
    raise
raise RuntimeError("conntrack hashsize write open unexpectedly succeeded")
PY
}

__check_host_fingerprint() {
	python3 - <<'PY'
import os
import re
import uuid

empty_paths = (
    "/proc/version",
    "/proc/partitions",
    "/proc/diskstats",
    "/proc/devices",
    "/proc/misc",
)
for path in empty_paths:
    if not os.path.isfile(path):
        raise RuntimeError(f"host fingerprint view is missing: {path}")
    if open(path, "rb").read() != b"":
        raise RuntimeError(f"host fingerprint view is not empty: {path}")

for path in (
    "/sys/block",
    "/sys/class/block",
    "/sys/dev/block",
):
    if not os.path.isdir(path) or os.listdir(path):
        raise RuntimeError(f"host block topology alias is not empty: {path}")
if "block" in os.listdir("/sys/devices/virtual"):
    raise RuntimeError("/sys/devices/virtual exposes its block subtree")
host_block_device = os.environ.get("CI_HOST_BLOCK_DEVICE", "")
if host_block_device and os.path.exists(host_block_device):
    raise RuntimeError(f"host block device remains reachable by absolute path: {host_block_device}")

boot_path = "/proc/sys/kernel/random/boot_id"
boot_id = open(boot_path, "r").read().strip()
if open(boot_path, "r").read().strip() != boot_id:
    raise RuntimeError("boot_id is not stable within the container")
parsed_boot_id = uuid.UUID(boot_id)
if parsed_boot_id.variant != uuid.RFC_4122 or parsed_boot_id.version != 4:
    raise RuntimeError(f"boot_id is not an RFC 4122 v4 UUID: {boot_id}")
if boot_id == os.environ.get("CI_HOST_BOOT_ID", ""):
    raise RuntimeError("boot_id equals the host boot_id")

dmi_id = "/sys/devices/virtual/dmi/id"
for path in (
    f"{dmi_id}/product_name",
    "/sys/class/dmi/id/product_name",
):
    if os.path.exists(path):
        raise RuntimeError(f"host DMI identity is exposed: {path}")
entries = os.listdir(dmi_id)
if entries != ["product_uuid"]:
    raise RuntimeError(f"DMI id exposes unexpected entries: {entries}")

product_uuid = open(f"{dmi_id}/product_uuid", "r").read().strip()
parsed_uuid = uuid.UUID(product_uuid)
if parsed_uuid.variant != uuid.RFC_4122 or parsed_uuid.version != 4:
    raise RuntimeError(f"product_uuid is not an RFC 4122 v4 UUID: {product_uuid}")
if product_uuid == os.environ.get("CI_HOST_PRODUCT_UUID", ""):
    raise RuntimeError("product_uuid equals the host product_uuid")

print("host-fingerprint-policy-ok")
PY
}

__check_module_autoload_deny() {
	python3 - <<'PY'
import socket

for family in (5, 30):
    try:
        socket.socket(family, socket.SOCK_DGRAM).close()
    except OSError:
        pass
PY
}

__check_veth_module_autoload_allow() {
	_left="nscell-veth0"
	_right="nscell-veth1"
	trap 'ip link del "$_left" 2>/dev/null || true' EXIT
	ip link add "$_left" type veth peer name "$_right"
	ip link show dev "$_left" >/dev/null
	ip link show dev "$_right" >/dev/null
	ip link del "$_left"
	trap - EXIT
	echo "veth-module-autoload-allow-ok"
}

__check_unix_diag_module_autoload_allow() {
	ss -lxH >/dev/null
	echo "unix-diag-module-autoload-allow-ok"
}

__check_netlink_diag_module_autoload_deny() {
	python3 - <<'PY'
import socket
import struct

NETLINK_SOCK_DIAG = 4
SOCK_DIAG_BY_FAMILY = 20
NLM_F_REQUEST = 0x1
NLM_F_DUMP = 0x300
AF_NETLINK = 16

payload = struct.pack("=BBHIIII", AF_NETLINK, 0, 0, 0, 0, 0, 0)
header = struct.pack("=IHHII", 16 + len(payload), SOCK_DIAG_BY_FAMILY, NLM_F_REQUEST | NLM_F_DUMP, 1, 0)
sock = socket.socket(socket.AF_NETLINK, socket.SOCK_DGRAM, NETLINK_SOCK_DIAG)
try:
    sock.settimeout(2.0)
    sock.sendto(header + payload, (0, 0))
    try:
        sock.recv(4096)
    except OSError:
        pass
finally:
    sock.close()
PY
}

__check_audit_log_flood() {
	python3 - <<'PY'
import ctypes
import os

os.makedirs("/tmp/m", exist_ok=True)
libc = ctypes.CDLL(None, use_errno=True)
denied = 0
for _ in range(1000):
    result = libc.mount(b"none", b"/tmp/m", b"ext4", 0, None)
    if result != 0:
        denied += 1
if denied != 1000:
    raise SystemExit(f"denied mount count = {denied}, want 1000")
PY
}

__check_seccomp_filter_shape() {
	# The runtime installs one merged cBPF filter (allow/errno/notify in a
	# single program). A second stacked filter would mean the old
	# SeccompNotif + policy split came back.
	_filters="$(awk '$1 == "Seccomp_filters:" { print $2 }' /proc/self/status)"
	if [ "$_filters" != "1" ]; then
		echo "expected exactly 1 seccomp filter, got ${_filters:-none}" >&2
		exit 1
	fi

	python3 - <<'PY'
import ctypes
import os
import platform
import signal
import sys

libc = ctypes.CDLL(None, use_errno=True)

# Native syscall still works under the merged filter.
if libc.syscall(ctypes.c_long(39)) <= 0:  # getpid
    raise SystemExit("native getpid failed under the merged seccomp filter")

if platform.machine() != "x86_64":
    print("seccomp-filter-shape-ok filters=1 x32=not-applicable")
    raise SystemExit(0)

# x32 syscall numbers share AUDIT_ARCH_X86_64 with bit 30 set. The 64-bit-only
# filter must reject them before the syscall dispatch, killing the caller with
# SIGSYS (SECCOMP_RET_KILL_PROCESS).
X32_SYSCALL_BIT = 0x40000000
pid = os.fork()
if pid == 0:
    libc.syscall(ctypes.c_long(X32_SYSCALL_BIT | 39))  # getpid | x32 bit
    os._exit(0)

_, status = os.waitpid(pid, 0)
if os.WIFEXITED(status):
    raise SystemExit(
        f"x32 syscall number was not rejected: child exited {os.WEXITSTATUS(status)}"
    )
if not os.WIFSIGNALED(status) or os.WTERMSIG(status) != signal.SIGSYS:
    raise SystemExit(
        f"x32 syscall number was not killed with SIGSYS: status={status:#x}"
    )
print("seccomp-filter-shape-ok filters=1 x32=sigsys")
PY
}

__check_control_plane_isolation() {
	for _path in /run/nscell/daemon.sock /run/nscell/capabilities; do
		if [ -e "$_path" ] || [ -L "$_path" ]; then
			echo "NSCell host control path is visible in the container: $_path" >&2
			exit 1
		fi
	done

	for _fd in /proc/1/fd/*; do
		case "$_fd" in
		/proc/1/fd/0 | /proc/1/fd/1 | /proc/1/fd/2)
			;;
		*)
			_target="$(readlink "$_fd" 2>/dev/null || true)"
			echo "container init inherited unexpected fd: $_fd -> $_target" >&2
			exit 1
			;;
		esac
	done

	for _fd in /proc/self/fd/*; do
		_target="$(readlink "$_fd" 2>/dev/null || true)"
		case "$_target" in
		*/run/nscell/*)
			echo "NSCell host control fd is inherited by the container: $_fd -> $_target" >&2
			exit 1
			;;
		esac
	done

	echo "control-plane-isolation-ok"
}

__check_process_identity_isolation() {
	if [ "$(id -u)" -ne 0 ] || [ "$(id -g)" -ne 0 ]; then
		echo "identity probe must run as container uid/gid 0" >&2
		exit 1
	fi

	read -r _uid_container _uid_host _uid_size </proc/self/uid_map
	read -r _gid_container _gid_host _gid_size </proc/self/gid_map
	for _value in \
		"$_uid_container" "$_uid_host" "$_uid_size" \
		"$_gid_container" "$_gid_host" "$_gid_size"; do
		case "$_value" in
		"" | *[!0-9]*)
			echo "invalid process id mapping value: $_value" >&2
			exit 1
			;;
		esac
	done

	if [ "$_uid_container" -ne 0 ] || [ "$_gid_container" -ne 0 ]; then
		echo "container root mapping does not start at uid/gid 0" >&2
		exit 1
	fi
	if [ "$_uid_host" -eq 0 ] || [ "$_gid_host" -eq 0 ]; then
		echo "container root process maps to host uid/gid 0" >&2
		exit 1
	fi
	if [ "$_uid_host" -ne "$_gid_host" ]; then
		echo "container process uid/gid mappings use different host bases" >&2
		exit 1
	fi
	if [ "$_uid_size" -lt 65536 ] || [ "$_gid_size" -lt 65536 ]; then
		echo "container process uid/gid mapping range is smaller than 65536" >&2
		exit 1
	fi

	echo "process-identity-isolation-ok host-base=${_uid_host} size=${_uid_size}"
}

__main() {
	case "${1:-}" in
		cgroup-delegation)
			__check_cgroup
			;;
		privileged-resource-negative-policy)
			__check_resources
			;;
		device-policy)
			__check_device_policy
			;;
		cgroup-subtree-mount-policy)
			__check_cgroup_subtree_mount_policy
			;;
		kernel-interface-file-policy)
			__check_kernel_interface_files
			;;
		cgroup-subtree-kernel-interface-file-policy)
			__check_cgroup_subtree_kernel_interface_files
			;;
		xattr-negative-policy)
			__check_xattr_negative_policy
			;;
		xattr-trusted-overlay-policy)
			__check_xattr_trusted_overlay_policy
			;;
		xattrat-mediation)
			__check_xattrat_mediation
			;;
		xattr-selinux-label-policy)
			__check_xattr_selinux_label_policy
			;;
		proc-sys-policy)
			__check_proc_sys
			;;
		sys-module-policy)
			__check_sys_module
			;;
		host-fingerprint-policy)
			__check_host_fingerprint
			;;
		module-autoload-deny)
			__check_module_autoload_deny
			;;
		veth-module-autoload-allow)
			__check_veth_module_autoload_allow
			;;
		unix-diag-module-autoload-allow)
			__check_unix_diag_module_autoload_allow
			;;
		netlink-diag-module-autoload-deny)
			__check_netlink_diag_module_autoload_deny
			;;
		audit-log-flood)
			__check_audit_log_flood
			;;
		control-plane-isolation)
			__check_control_plane_isolation
			;;
		seccomp-filter-shape)
			__check_seccomp_filter_shape
			;;
		process-identity-isolation)
			__check_process_identity_isolation
			;;
		*)
			echo "usage: $0 {cgroup-delegation|privileged-resource-negative-policy|device-policy|cgroup-subtree-mount-policy|kernel-interface-file-policy|cgroup-subtree-kernel-interface-file-policy|xattr-negative-policy|xattr-trusted-overlay-policy|xattrat-mediation|xattr-selinux-label-policy|proc-sys-policy|sys-module-policy|host-fingerprint-policy|module-autoload-deny|veth-module-autoload-allow|unix-diag-module-autoload-allow|netlink-diag-module-autoload-deny|audit-log-flood|control-plane-isolation|process-identity-isolation|seccomp-filter-shape}" >&2
			exit 2
			;;
	esac
}

__main "$@"
