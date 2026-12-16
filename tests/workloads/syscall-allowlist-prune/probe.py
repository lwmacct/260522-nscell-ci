#!/usr/bin/env python3
import ctypes
import errno
import os


AT_FDCWD = -100

libc = ctypes.CDLL(None, use_errno=True)
libc.syscall.restype = ctypes.c_long


def syscall(number, *args):
    ctypes.set_errno(0)
    result = libc.syscall(ctypes.c_long(number), *args)
    return result, ctypes.get_errno()


def expect_refused(name, number, *args):
    result, err = syscall(number, *args)
    if result == 0 or err != errno.EPERM:
        raise SystemExit(
            f"{name}: expected EPERM, got result={result} errno={err} ({os.strerror(err)})"
        )
    print(f"syscall-allowlist-refused {name} errno={err}")


def expect_ok(name, result):
    value, err = result
    if value < 0:
        raise SystemExit(
            f"{name}: expected success, got errno {err} ({os.strerror(err)})"
        )
    print(f"syscall-allowlist-ok {name}")
    return value


def close_fd(name, fd):
    try:
        os.close(fd)
    except OSError as exc:
        raise SystemExit(f"{name}: close failed with errno {exc.errno}") from exc


def main():
    fd = os.open("/etc/hostname", os.O_RDONLY | os.O_CLOEXEC)
    print("syscall-allowlist-ok openat")
    close_fd("openat", fd)

    fd = expect_ok("epoll_create1", syscall(291, ctypes.c_int(0)))
    close_fd("epoll_create1", fd)

    fd = expect_ok("eventfd2", syscall(290, ctypes.c_uint(0), ctypes.c_int(0)))
    close_fd("eventfd2", fd)

    mask = ctypes.c_uint64(0)
    fd = expect_ok(
        "signalfd4",
        syscall(289, ctypes.c_int(-1), ctypes.byref(mask), ctypes.c_size_t(8), ctypes.c_int(0)),
    )
    close_fd("signalfd4", fd)

    directory = os.open("/", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        buffer = ctypes.create_string_buffer(1024)
        expect_ok(
            "getdents64",
            syscall(217, ctypes.c_int(directory), buffer, ctypes.c_size_t(len(buffer))),
        )
    finally:
        os.close(directory)

    probe = "/tmp/nscell-syscall-allowlist-probe"
    with open(probe, "w", encoding="utf-8") as handle:
        handle.write("x")
    os.utime(probe, None)
    print("syscall-allowlist-ok utimensat")
    os.unlink(probe)

    creat_path = b"/tmp/nscell-creat-ok"
    fd = expect_ok("creat", syscall(85, ctypes.c_char_p(creat_path), ctypes.c_uint(0o600)))
    close_fd("creat", fd)
    os.unlink(creat_path)

    fd = expect_ok("epoll_create", syscall(213, ctypes.c_int(1)))
    close_fd("epoll_create", fd)
    expect_refused(
        "epoll_ctl_old",
        214,
        ctypes.c_int(-1),
        ctypes.c_int(0),
        ctypes.c_int(-1),
        None,
    )
    expect_refused(
        "epoll_wait_old",
        215,
        ctypes.c_int(-1),
        None,
        ctypes.c_int(1),
        ctypes.c_int(0),
    )
    expect_refused("eventfd", 284, ctypes.c_uint(0), ctypes.c_int(0))
    expect_refused(
        "futimesat",
        261,
        ctypes.c_int(AT_FDCWD),
        ctypes.c_char_p(b"/tmp/nscell-futimesat-refused"),
        None,
    )
    expect_refused("get_thread_area", 211, None)
    expect_refused(
        "getdents",
        78,
        ctypes.c_int(-1),
        None,
        ctypes.c_size_t(0),
    )
    expect_refused("modify_ldt", 154, ctypes.c_int(0), None, ctypes.c_int(0))
    expect_refused(
        "remap_file_pages",
        216,
        None,
        ctypes.c_ulong(0),
        ctypes.c_ulong(0),
        ctypes.c_int(0),
        ctypes.c_int(0),
    )
    expect_refused("set_thread_area", 205, None)
    expect_refused("signalfd", 282, ctypes.c_int(-1), None, ctypes.c_int(0))
    expect_refused("utime", 132, ctypes.c_char_p(b"/tmp/nscell-utime-refused"), None)
    expect_refused("utimes", 235, ctypes.c_char_p(b"/tmp/nscell-utimes-refused"), None)

    print("syscall-allowlist-probe-ok")


if __name__ == "__main__":
    main()
