#!/usr/bin/env python3
import ctypes
import errno
import fcntl
import os
import struct


AT_EMPTY_PATH = 0x1000


def _ioc(direction, kind, number, size):
    return (direction << 30) | (size << 16) | (ord(kind) << 8) | number



FS_IOC_GETFLAGS = _ioc(2, "f", 1, 8)
FS_IOC_SETFLAGS = _ioc(1, "f", 2, 8)
FS_IOC_FSGETXATTR = _ioc(2, "X", 31, 28)
FS_IOC_FSSETXATTR = _ioc(1, "X", 32, 28)

libc = ctypes.CDLL(None, use_errno=True)
libc.syscall.restype = ctypes.c_long


def file_attr_syscall(number, fd, flags=AT_EMPTY_PATH):
    buffer = ctypes.create_string_buffer(24)
    ctypes.set_errno(0)
    result = libc.syscall(
        ctypes.c_long(number),
        ctypes.c_int(fd),
        None,
        ctypes.c_void_p(ctypes.addressof(buffer)),
        ctypes.c_size_t(24),
        ctypes.c_uint(flags),
    )
    return result, ctypes.get_errno()


def ioctl(fd, operation, argument=None, mutate=False):
    try:
        if mutate:
            fcntl.ioctl(fd, operation, argument, True)
        else:
            fcntl.ioctl(fd, operation, argument)
        return 0, 0
    except OSError as exc:
        return -1, exc.errno


def expect_ok(label, result):
    value, err = result
    if value != 0:
        raise SystemExit(
            f"{label}: expected success, got errno {err} ({os.strerror(err)})"
        )
    print(f"file-attr-ok {label}")


def expect_denied(label, result, allowed=(errno.EPERM, errno.ENOTTY)):
    value, err = result
    if value == 0 or err not in allowed:
        raise SystemExit(
            f"{label}: expected denial in {allowed}, got errno {err}"
        )
    print(f"file-attr-refused {label} errno={err}")


def main():
    with open("/tmp/probe", "w", encoding="utf-8") as probe:
        probe.write("x")

    fd = os.open("/tmp/probe", os.O_RDONLY)
    try:
        expect_ok("sys-setattr-own", file_attr_syscall(469, fd))
        fsxattr = bytearray(28)
        struct.pack_into("<I", fsxattr, 0, 0x80)  # FS_XFLAG_NODUMP
        expect_ok("ioctl-fssetxattr-own", ioctl(fd, FS_IOC_FSSETXATTR, fsxattr, True))
        expect_ok(
            "ioctl-setflags-own",
            ioctl(fd, FS_IOC_SETFLAGS, struct.pack("q", 0x80)),
        )
    finally:
        os.close(fd)

    fd = os.open("/etc/hostname", os.O_RDONLY)
    try:
        expect_ok("sys-getattr-own", file_attr_syscall(468, fd))
        expect_ok(
            "ioctl-fsgetxattr-own",
            ioctl(fd, FS_IOC_FSGETXATTR, bytearray(28), True),
        )
        expect_ok(
            "ioctl-getflags-own",
            ioctl(fd, FS_IOC_GETFLAGS, bytearray(8), True),
        )
    finally:
        os.close(fd)

    for path, label in (
        ("/proc/sys/kernel/ostype", "proc-sys"),
        ("/proc/cpuinfo", "virtfs"),
    ):
        fd = os.open(path, os.O_RDONLY)
        try:
            fsxattr = bytearray(28)
            struct.pack_into("<I", fsxattr, 0, 0x80)
            expect_denied(
                f"sys-setattr-{label}",
                file_attr_syscall(469, fd),
                (errno.EPERM,),
            )
            expect_denied(
                f"ioctl-fssetxattr-{label}",
                ioctl(fd, FS_IOC_FSSETXATTR, fsxattr, True),
            )
            expect_denied(
                f"ioctl-setflags-{label}",
                ioctl(fd, FS_IOC_SETFLAGS, struct.pack("q", 0x80)),
            )
        finally:
            os.close(fd)

    for path in ("/proc/version", "/sys/kernel/vmcoreinfo"):
        fd = os.open(path, os.O_RDONLY)
        try:
            value, err = file_attr_syscall(468, fd)
            if value != 0 and err not in (0, errno.EOPNOTSUPP, errno.ENOTTY):
                raise SystemExit(f"sys-getattr-{path}: unexpected errno {err}")
            print(f"file-attr-ok sys-getattr-{path} errno={err}")
        finally:
            os.close(fd)

    print("file-attr-probe-ok")


if __name__ == "__main__":
    main()
