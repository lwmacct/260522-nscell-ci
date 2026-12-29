#!/usr/bin/env bash
# shellcheck disable=SC2154

# CI asserts metrics by their nscell_ names. The daemon's default metrics
# prefix is m_260522_nscell_, so the shared scraper normalizes the configured
# prefix back to nscell_ for the assertions instead of hardcoding it in every
# workload.
_metrics_prefix="${NSCELL_CI_METRICS_PREFIX:-m_260522_nscell_}"
_metrics_url="${NSCELL_CI_METRICS_URL:-}"
declare -a _metrics_curl=()

# The daemon listens on tcp:// (the public CI VM unit: 127.0.0.1:9618) or on a
# unix socket (the deployment unit: unix:///run/nscell/metrics.sock, which the
# vmagent scrapes). NSCELL_CI_METRICS_URL pins the endpoint; otherwise read the
# listener from the running daemon so a lab device laid out by repo-deployment
# runs the same metric assertions as a public CI VM.
__metrics_detect_endpoint() {
	local _pid _listen _endpoint

	_endpoint="${NSCELL_CI_METRICS_URL:-}"
	if [[ -z "${_endpoint}" ]]; then
		_pid="$(systemctl show nscell-daemon.service --property=MainPID --value 2>/dev/null)"
		if [[ -n "${_pid}" && "${_pid}" != 0 && -r "/proc/${_pid}/cmdline" ]]; then
			_listen="$(
				tr '\0' '\n' <"/proc/${_pid}/cmdline" |
					awk '
						$0 == "--metrics.listen" { getline; print; exit }
						index($0, "--metrics.listen=") == 1 { print substr($0, 17); exit }
					'
			)"
		fi
		_endpoint="${_listen:-tcp://127.0.0.1:9618}"
	fi
	_metrics_curl=()
	case "${_endpoint}" in
	unix://*)
		_metrics_curl=(--unix-socket "${_endpoint#unix://}")
		_endpoint="http://localhost/metrics"
		;;
	esac
	_endpoint="${_endpoint#tcp://}"
	case "${_endpoint}" in
	http://* | https://*) ;;
	*) _endpoint="http://${_endpoint}" ;;
	esac
	case "${_endpoint}" in
	*/metrics | */metrics/*) ;;
	*) _endpoint="${_endpoint%/}/metrics" ;;
	esac
	_metrics_url="${_endpoint}"
}

__metrics_curl() {
	__metrics_detect_endpoint
	curl -fsS ${_metrics_curl[@]+"${_metrics_curl[@]}"} "${_metrics_url}"
}

__metrics_scrape() {
	__metrics_curl |
		awk -v _prefix="${_metrics_prefix}" '
			index($0, _prefix) == 1 { print "nscell_" substr($0, length(_prefix) + 1); next }
			{ print }
		'
}
