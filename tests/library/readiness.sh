#!/usr/bin/env bash
# shellcheck disable=SC2154 # Variables are initialized by tests/library/env.sh.

__assert_nscell_ready() {
	__log "checking nscell services"
	systemctl is-active --quiet nscell-daemon.service
	grep -q "Ready ..." "$_daemon_log"
	! grep -q "ID-mapped mounts are required" "$_daemon_log"
	! grep -q "overlayfs on ID-mapped mounts is required" "$_daemon_log"
	__wait_for_docker_runtime
}

__wait_for_docker_runtime() {
	local _attempt

	for _attempt in $(seq 1 30); do
		if docker info --format '{{json .Runtimes}}' 2>/dev/null |
			jq -e 'has("nscell")' >/dev/null; then
			return 0
		fi
		sleep 2
	done

	docker info --format '{{json .Runtimes}}' | jq -e 'has("nscell")' >/dev/null
}

# The managed unit brings the daemon back after a crash on its own
# (Restart=on-failure with a start limit, see the NSCell repo-deployment
# skill). Workloads that kill the daemon wait for that instead of starting
# it by hand, so the gate covers the self-healing path, and they pin the
# policy so a unit template drift fails here first.
__wait_for_daemon_self_recovery() {
	local _attempt _restart

	_restart="$(systemctl show --property Restart --value nscell-daemon.service)"
	if [[ "${_restart}" != "on-failure" ]]; then
		echo "nscell-daemon.service Restart=${_restart}, expected on-failure" >&2
		return 1
	fi
	for _attempt in $(seq 1 45); do
		if systemctl is-active --quiet nscell-daemon.service; then
			__assert_nscell_ready
			return 0
		fi
		sleep 1
	done
	echo "systemd did not restart nscell-daemon.service after the crash" >&2
	systemctl status nscell-daemon.service --no-pager >&2 || true
	return 1
}
