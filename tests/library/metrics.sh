#!/usr/bin/env bash
# shellcheck disable=SC2154

# CI asserts metrics by their nscell_ names. The daemon's default metrics
# prefix is m_260522_nscell_, so the shared scraper normalizes the configured
# prefix back to nscell_ for the assertions instead of hardcoding it in every
# workload.
_metrics_url="${NSCELL_CI_METRICS_URL:-http://127.0.0.1:9618/metrics}"
_metrics_prefix="${NSCELL_CI_METRICS_PREFIX:-m_260522_nscell_}"

__metrics_scrape() {
	curl -fsS "${_metrics_url}" |
		awk -v _prefix="${_metrics_prefix}" '
			index($0, _prefix) == 1 { print "nscell_" substr($0, length(_prefix) + 1); next }
			{ print }
		'
}
