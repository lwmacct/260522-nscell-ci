# syntax=docker/dockerfile:1.7
#
# VM host for the public workload CI. test-vm.yml runs this image as the job
# container (privileged, host cgroup namespace, /usr/lib/modules bind-mounted)
# and starts the Incus daemon through the package wrapper without systemd, so a
# job never installs a hypervisor and the hypervisor is exactly the version
# pinned here.
#
# INCUS_VERSION is the single pin for the hypervisor. Zabbly's stable suite
# keeps only the latest two builds per distribution, so a rebuild fails once
# this version has been rotated out; that failure is the prompt for a
# deliberate bump. QEMU and OVMF come from the Ubuntu archive and move only
# when this image is rebuilt.
#
# The GitHub runner image preinstalls some of what the daemon needs; a plain
# Ubuntu container does not. Everything the job relies on is therefore listed
# here: nftables (the daemon's firewall backend), iptables for the FORWARD
# rules, procps for sysctl, kmod for modprobe vhost_vsock, qemu-utils for the
# image check, git for actions/checkout, and a checksum-pinned oras for the
# registry login and pull.
FROM docker.io/library/ubuntu:26.04

ARG DEBIAN_FRONTEND=noninteractive
ARG INCUS_VERSION=1:7.8-ubuntu26.04-202612181627
ARG ORAS_VERSION=1.3.3
ARG ORAS_SHA256=9ce999f8d2de03fc03968b29d743077a58783e545e5eaa53917ca177352d0e59
ARG IMAGE_CHANNEL=vm-host
ARG VCS_REF=unknown

ENV container=docker

RUN <<'RUN_EOF'
set -eux

__main() {
	local _architecture _codename _incus_version _oras_sha256 _oras_version

	_incus_version="${INCUS_VERSION}"
	_oras_version="${ORAS_VERSION}"
	_oras_sha256="${ORAS_SHA256}"
	. /etc/os-release
	_codename="${VERSION_CODENAME}"
	_architecture="$(dpkg --print-architecture)"

	apt-get update
	apt-get install --yes --no-install-recommends ca-certificates curl
	install -d -m 0755 /etc/apt/keyrings
	curl --fail --silent --show-error --location \
		https://pkgs.zabbly.com/key.asc \
		--output /etc/apt/keyrings/zabbly.asc
	cat >/etc/apt/sources.list.d/zabbly-incus-stable.sources <<EOS
Enabled: yes
Types: deb
URIs: https://pkgs.zabbly.com/incus/stable
Suites: ${_codename}
Components: main
Architectures: ${_architecture}
Signed-By: /etc/apt/keyrings/zabbly.asc
EOS
	apt-get update
	apt-get install --yes --no-install-recommends \
		ca-certificates \
		curl \
		dnsmasq-base \
		gdisk \
		git \
		iptables \
		iputils-ping \
		jq \
		nftables \
		ovmf \
		procps \
		qemu-system-modules-spice \
		qemu-system-x86 \
		qemu-utils \
		xz-utils \
		"incus=${_incus_version}"
	test "$(dpkg-query --show --showformat='${Version}' incus)" = "${_incus_version}"
	apt-get clean
	rm -rf /var/lib/apt/lists/*

	curl --fail --silent --show-error --location \
		"https://github.com/oras-project/oras/releases/download/v${_oras_version}/oras_${_oras_version}_linux_amd64.tar.gz" \
		--output /tmp/oras.tar.gz
	printf '%s  %s\n' "${_oras_sha256}" /tmp/oras.tar.gz | sha256sum --check --
	tar --extract --gzip --file /tmp/oras.tar.gz --directory /usr/local/bin oras
	rm -f /tmp/oras.tar.gz
	oras version
	incus version
}

__main "$@"
RUN_EOF

LABEL org.opencontainers.image.source="https://github.com/lwmacct/260522-nscell-ci" \
	org.opencontainers.image.description="Pinned Incus and QEMU VM host for the NSCell runtime CI job container" \
	org.opencontainers.image.version="${IMAGE_CHANNEL}" \
	org.opencontainers.image.revision="${VCS_REF}"
