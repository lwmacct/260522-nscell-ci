#!/usr/bin/env python3
import errno
import math
import os
import re
import resource
import socket
import subprocess
import threading
import time


CGROUP_ROOT = "/sys/fs/cgroup"
# /proc reports CPU time in USER_HZ ticks, fixed at 100 on Linux.
USER_HZ = 100
IDLE_USAGE_LIMIT_PERCENT = 10.0
IDLE_BUSY_TICK_TOLERANCE = 1
IDLE_WINDOW_SECONDS = 1.0
CPU_SYSFS_ROOT = "/sys/devices/system/cpu"
SEEKABLE_PROCFS_PATHS = [
    "/proc/uptime",
    "/proc/swaps",
    "/proc/sys/kernel/random/boot_id",
    "/sys/devices/virtual/dmi/id/product_uuid",
    "/sys/module/nf_conntrack/parameters/hashsize",
]
# procfs sysctl files such as /proc/sys/net/ipv4/neigh/lo/retrans_time
# return EOF for pread at offset > 0 on the host itself; they are not
# seekable and are intentionally not asserted here.


def optional_env_int(name):
    value = os.environ.get(name)
    if value is None:
        return None
    return int(value)


def read_text(path):
    with open(path, "r", encoding="utf-8") as file:
        return file.read().strip()


def parse_cpuinfo_processors():
    processors = []
    with open("/proc/cpuinfo", "r", encoding="utf-8") as file:
        for line in file:
            if not line.startswith("processor"):
                continue
            fields = line.split(":", 1)
            if len(fields) != 2:
                raise RuntimeError(f"malformed processor line: {line.rstrip()}")
            processors.append(int(fields[1].strip()))
    return processors


def parse_proc_stat_cpu_indices():
    indices = []
    with open("/proc/stat", "r", encoding="utf-8") as file:
        for line in file:
            match = re.match(r"^cpu([0-9]+)\s", line)
            if match:
                indices.append(int(match.group(1)))
    return indices


def read_proc_stat_total():
    with open("/proc/stat", "r", encoding="utf-8") as file:
        line = file.readline()
    fields = line.split()
    if not fields or fields[0] != "cpu":
        raise RuntimeError(f"malformed /proc/stat cpu line: {line.rstrip()}")
    values = [int(value) for value in fields[1:]]
    if len(values) < 4:
        raise RuntimeError(f"/proc/stat cpu line has too few fields: {line.rstrip()}")
    idle = values[3] + (values[4] if len(values) > 4 else 0)
    total = sum(values)
    busy = total - idle
    return busy, total


def cpu_usage_percent(first, second):
    busy_delta = second[0] - first[0]
    total_delta = second[1] - first[1]
    if total_delta <= 0:
        raise RuntimeError(f"non-positive /proc/stat total delta: {total_delta}")
    return busy_delta * 100.0 / total_delta


def affinity_count():
    try:
        return len(os.sched_getaffinity(0))
    except AttributeError:
        output = subprocess.check_output(["nproc"], text=True).strip()
        return int(output)


def assert_visible_cpu_count(expected):
    processors = parse_cpuinfo_processors()
    stat_indices = parse_proc_stat_cpu_indices()
    print(f"cpuinfo processors={processors}")
    print(f"proc_stat cpu_indices={stat_indices}")

    if len(processors) != expected:
        raise RuntimeError(f"/proc/cpuinfo exposes {len(processors)} processors, want {expected}")
    if processors != list(range(expected)):
        raise RuntimeError(f"/proc/cpuinfo processors are not renumbered from 0: {processors}")
    if len(stat_indices) != expected:
        raise RuntimeError(f"/proc/stat exposes {len(stat_indices)} per-CPU lines, want {expected}")
    if stat_indices != list(range(expected)):
        raise RuntimeError(f"/proc/stat CPU lines are not trimmed from 0: {stat_indices}")


def assert_affinity(expected_visible, should_match):
    count = affinity_count()
    cpuset = read_text(os.path.join(CGROUP_ROOT, "cpuset.cpus"))
    effective = read_text(os.path.join(CGROUP_ROOT, "cpuset.cpus.effective"))
    print(f"affinity_count={count} cpuset.cpus={cpuset!r} cpuset.cpus.effective={effective!r}")

    if should_match and count != expected_visible:
        raise RuntimeError(f"affinity CPU count={count}, want {expected_visible}")


def assert_cpu_max_present():
    cpu_max = read_text(os.path.join(CGROUP_ROOT, "cpu.max"))
    print(f"cpu.max={cpu_max}")
    if not cpu_max:
        raise RuntimeError("cpu.max is empty")


def assert_seekable_procfs():
    for path in SEEKABLE_PROCFS_PATHS:
        fd = os.open(path, os.O_RDONLY)
        try:
            small = os.pread(fd, 2, 0)
            rest = os.pread(fd, 4096, 2)
            first = os.pread(fd, 4096, 0)
            second = os.pread(fd, 4096, 1)
            os.lseek(fd, 0, os.SEEK_SET)
        finally:
            os.close(fd)

        if path == "/proc/uptime":
            if len(small) != 2 or not rest.endswith(b"\n"):
                raise RuntimeError(
                    f"{path}: small pread(2, 0)+pread(4096, 2) = {small!r} + {rest!r}"
                )
        elif small + rest != first:
            raise RuntimeError(
                f"{path}: small pread(2, 0)+pread(4096, 2) = {small + rest!r}, want {first!r}"
            )
        want = max(len(first) - 1, 0)
        if len(second) != want:
            raise RuntimeError(
                f"{path}: pread(1) returned {len(second)} bytes, want {want}"
            )
        print(f"seekable_procfs path={path} bytes0={len(first)} bytes1={len(second)}")


def assert_hwmon_hidden():
    hwmon_root = "/sys/class/hwmon"
    if os.path.isdir(hwmon_root):
        entries = os.listdir(hwmon_root)
        if entries:
            raise RuntimeError(f"{hwmon_root} exposed host sensors: {entries}")
    direct = os.path.join(hwmon_root, "hwmon0")
    try:
        os.stat(direct)
    except FileNotFoundError:
        pass
    else:
        raise RuntimeError(f"direct lookup exposed hidden hwmon path: {direct}")
    print("hwmon_hidden=true")


def assert_virtual_net_sysfs_not_stale():
    tx_path = "/sys/devices/virtual/net/lo/statistics/tx_packets"
    before = int(read_text(tx_path))
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        for _ in range(3):
            sock.sendto(b"nscell-probe", ("127.0.0.1", 9))
    finally:
        sock.close()
    after = int(read_text(tx_path))
    if after <= before:
        raise RuntimeError(f"{tx_path} stayed stale after loopback traffic: before={before} after={after}")
    print(f"virtual_net_lo_tx_packets before={before} after={after}")


def assert_cpu_sysfs_passthrough_contract():
    online_path = os.path.join(CPU_SYSFS_ROOT, "online")
    for _ in range(32):
        online = read_text(online_path)
        if not online:
            raise RuntimeError(f"{online_path} is empty")

    for entry in os.scandir(CPU_SYSFS_ROOT):
        if not re.fullmatch(r"cpu[0-9]+", entry.name):
            continue
        thermal_path = os.path.join(entry.path, "thermal_throttle")
        if os.path.lexists(thermal_path):
            raise RuntimeError(f"hidden CPU thermal path is visible: {thermal_path}")

    direct_thermal_path = os.path.join(CPU_SYSFS_ROOT, "cpu0", "thermal_throttle")
    try:
        os.stat(direct_thermal_path)
    except FileNotFoundError:
        pass
    else:
        raise RuntimeError(f"direct lookup exposed hidden CPU thermal path: {direct_thermal_path}")

    try:
        fd = os.open(online_path, os.O_WRONLY | os.O_CLOEXEC)
    except OSError as error:
        if error.errno not in (errno.EPERM, errno.EACCES, errno.EROFS):
            raise RuntimeError(f"write-capable CPU sysfs open failed with unexpected errno: {error}") from error
    else:
        os.close(fd)
        raise RuntimeError(f"write-capable CPU sysfs open unexpectedly succeeded: {online_path}")

    print(f"cpu_sysfs_passthrough_path={online_path} reads=32 thermal_hidden=true write_open=denied")


def self_cpu_ticks():
    usage = resource.getrusage(resource.RUSAGE_SELF)
    return (usage.ru_utime + usage.ru_stime) * USER_HZ


def assert_idle_cpu_usage_low():
    first = read_proc_stat_total()
    first_self = self_cpu_ticks()
    time.sleep(IDLE_WINDOW_SECONDS)
    second = read_proc_stat_total()
    second_self = self_cpu_ticks()
    busy_delta = second[0] - first[0]
    total_delta = second[1] - first[1]
    if total_delta <= 0:
        if busy_delta <= IDLE_BUSY_TICK_TOLERANCE:
            print(f"idle_proc_stat_usage=0.00% first={first} second={second} zero_total_delta=true")
            return
        raise RuntimeError(f"non-positive /proc/stat total delta: {total_delta}, busy_delta={busy_delta}")

    # The probe shares the cgroup it measures: parsing the first snapshot and
    # opening the second one is its own CPU, not background load.
    self_delta = max(0.0, second_self - first_self)
    background_busy = max(0, busy_delta - math.floor(self_delta + 0.5))
    usage = background_busy * 100.0 / total_delta
    print(
        f"idle_proc_stat_usage={usage:.2f}% first={first} second={second} "
        f"busy_delta={busy_delta} self_delta_ticks={self_delta:.2f}"
    )
    if usage > IDLE_USAGE_LIMIT_PERCENT and background_busy > IDLE_BUSY_TICK_TOLERANCE:
        raise RuntimeError(
            f"idle /proc/stat CPU usage is {usage:.2f}% ({background_busy}/{total_delta} background busy ticks), "
        )


def burn_cpu(stop_event):
    value = 0
    while not stop_event.is_set():
        value = (value * 1664525 + 1013904223) & 0xFFFFFFFF
    return value


def assert_busy_cpu_usage_near_quota():
    stop = threading.Event()
    worker = threading.Thread(target=burn_cpu, args=(stop,), daemon=True)
    worker.start()
    try:
        time.sleep(0.2)
        first = read_proc_stat_total()
        time.sleep(2.0)
        second = read_proc_stat_total()
    finally:
        stop.set()
        worker.join(timeout=1.0)

    usage = cpu_usage_percent(first, second)
    print(f"busy_proc_stat_usage={usage:.2f}% first={first} second={second}")
    if usage < 75.0 or usage > 125.0:
        raise RuntimeError(f"busy /proc/stat CPU usage is {usage:.2f}%, want near 100% of quota")


def assert_uptime_idle_column(expected_visible, quota_limited):
    with open("/proc/uptime", "r", encoding="utf-8") as file:
        fields = file.read().split()
    if len(fields) != 2:
        raise RuntimeError(f"/proc/uptime fields = {fields}, want two values")
    uptime, idle = float(fields[0]), float(fields[1])
    if uptime <= 0 or idle < 0:
        raise RuntimeError(f"/proc/uptime invalid values: uptime={uptime} idle={idle}")
    max_idle = expected_visible * uptime + 1.0
    if idle > max_idle:
        raise RuntimeError(f"/proc/uptime idle={idle} exceeds visible capacity bound {max_idle:.2f}")
    if quota_limited and idle >= uptime:
        raise RuntimeError(f"/proc/uptime idle={idle} >= uptime={uptime}")
    if not quota_limited and idle <= 0:
        raise RuntimeError(f"/proc/uptime idle={idle} <= 0 on unlimited container")
    print(f"uptime_columns uptime={uptime:.2f} idle={idle:.2f}")


def main():
    expected_visible = optional_env_int("CI_PROCFS_CPU_EXPECT_VISIBLE")
    if expected_visible is None and os.environ.get("CI_PROCFS_CPU_EXPECT_VISIBLE_FROM_AFFINITY") == "1":
        expected_visible = affinity_count()
    if expected_visible is None:
        raise RuntimeError("missing CPU expectation: set CI_PROCFS_CPU_EXPECT_VISIBLE or CI_PROCFS_CPU_EXPECT_VISIBLE_FROM_AFFINITY=1")
    should_match = os.environ.get("CI_PROCFS_CPU_EXPECT_AFFINITY_MATCH") == "1"
    check_usage = os.environ.get("CI_PROCFS_CPU_CHECK_USAGE") == "1"
    check_idle = os.environ.get("CI_PROCFS_CPU_CHECK_IDLE") == "1"

    assert_cpu_max_present()
    assert_seekable_procfs()
    assert_hwmon_hidden()
    assert_virtual_net_sysfs_not_stale()
    assert_cpu_sysfs_passthrough_contract()
    assert_visible_cpu_count(expected_visible)
    assert_affinity(expected_visible, should_match)
    if check_idle:
        assert_idle_cpu_usage_low()
    if check_usage:
        assert_idle_cpu_usage_low()
        assert_busy_cpu_usage_near_quota()
        assert_uptime_idle_column(expected_visible, quota_limited=True)
    elif not check_idle:
        assert_uptime_idle_column(expected_visible, quota_limited=False)
    print("procfs-cpu-probe-ok")


if __name__ == "__main__":
    main()
