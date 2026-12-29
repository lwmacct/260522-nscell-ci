# NSCell Runtime CI

This public repository runs NSCell runtime workload validation in disposable
virtual machines with the BPF LSM gate enforced in strict mode.

The workflow intentionally does not mirror any product repository CI. It checks
only the resources needed by runtime validation:

- passwordless sudo and systemd-managed Docker
- Docker daemon restart and custom runtime registration
- privileged container mount behavior
- BTF, bpffs, and active BPF LSM
- ID-mapped bind mounts and overlayfs on top of the mapped mount

Every workflow validates binaries extracted from one public
`ghcr.io/lwmacct/260522-nscell` image. Callers pass either an immutable digest
or a tag such as `commit-<commit id>`; the run resolves the reference once
before the VM matrix starts. The runtime setup, gate check, diagnostics, and
workload flow live in this repository under `scripts/ci.sh` and `tests/`.

All runtime workloads are stored in `tests/workloads/`. `tests/manifest.json`
is the single catalog for VM availability, target classes, target timeouts, and
compatible VM target groups. Every target declares one class (`preflight`,
`contract`, `policy`, `semantics`, `runtime`, or `experiment`), and the
`smoke`, `quick`, `runtime`, and `gate` suites are compositions of those
classes rather than hand-maintained member lists. The release gate is `gate`.
A target name and a group name are one namespace: both are selection tokens.
A token is lowercase kebab-case (`^[a-z0-9][a-z0-9-]*$`), is never a command
word (`all`, `cleanup`, `parallel`, `run`), and never means two things at once,
so a group may not reuse a target name. That token is the directory under
`tests/workloads/`, the `targets=` item (`io-uring-policy`, not
`io_uring-policy`), and the matrix entry that becomes one job, one VM, and one
diagnostics artifact. `tests/manifest.sh` owns the rule and refuses a manifest
that breaks it, and re-derives the targets behind a token before a VM boots.
Selecting a suite bundles targets that share a group into one runner, VM,
runtime installation, and diagnostics artifact, while daemon-mutating and heavy
workloads remain isolated. Selecting explicit `targets` instead runs one target
per VM, because no group token stands for that entry; `experiment` targets are
only reachable that way.

Runtime host setup starts from a clean daemon state by default. The explicit-storage
workload verifies that host binds survive stop/start and daemon restart while the
old epoch's runtime state, capability, process, and FUSE mount are gone.

The expensive Ubuntu 26.04 systemd environment is published separately as
`ghcr.io/lwmacct/260522-nscell-ci:systemd-pid1-latest`. Only the
`systemd-pid1` workload pulls it, on demand. The probe script and systemd unit
remain under `tests/workloads/systemd-pid1/` and are injected at test time, so
the published image contains no workload assertions.

The hypervisor is published as well. `ghcr.io/lwmacct/260522-nscell-ci:vm-host-latest`
is the job container of every `Test workloads in VM` job: it carries the Incus
build pinned in `containers/vm-host/Dockerfile` together with QEMU and OVMF
from Ubuntu 26.04, `nftables`, and a checksum-pinned `oras`. The job runs
privileged with the host cgroup namespace and a read-only `/usr/lib/modules`
bind mount, starts the daemon through the package wrapper without systemd,
loads `vhost_vsock`, and creates the managed bridge inside the network the
runner assigns to the job. Nothing is installed on the runner; `Setup Incus VM
host` is a daemon start, `incus admin init --minimal`, and two FORWARD rules. A
push that changes `containers/vm-host/` rebuilds and republishes the image, and
the Zabbly version pin makes a stale rebuild fail instead of drifting.

`Test workloads in VM` is the entry point for the product release workflow and
for manual runs. The release workflow passes the immutable digest it just built
together with a suite and an optional target list, while manual runs may pass a
tag such as `commit-<commit id>`. Choosing the `smoke` suite selects only the
standalone `smoke` probe. Explicit targets bypass the suite selection for
focused debugging. Runs, billing, matrix jobs, logs, and artifacts remain in
this public repository. The test runner fetches the selected linux/amd64 image
manifest and layers, extracts `/usr/local/bin/nscell`, then installs the binary
and the `nscell-daemon.service` systemd unit.

`Check main` validates every direct push to `main`. It always runs repository
static checks and adds VM smoke coverage when runtime test files or
Actions change. The smoke run pulls `ghcr.io/lwmacct/260522-nscell:latest`,
so CI changes are always exercised against the current released NSCell image.
This repository does not use a pull-request workflow.

The dedicated Ubuntu VM image and its nested Incus validation workflows are
documented in [`docs/nscell-vm.md`](docs/nscell-vm.md).
Runtime workflow inputs, target coverage, and disposable-runner environment
variables are documented in [`docs/runtime-tests.md`](docs/runtime-tests.md).
Failed workflow, readiness, and workload triage steps are documented in
[`docs/troubleshooting.md`](docs/troubleshooting.md).
