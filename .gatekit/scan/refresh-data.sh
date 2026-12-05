#!/usr/bin/env bash
# refresh-data.sh — on the first scan of each day, download today's CVE lists and virus signatures.
#
#   grype    its vulnerability database
#   trivy    its vulnerability database
#   clamav   its virus signatures
#
# Runs once a day per machine. A list that could not be refreshed is written to
# <results>/stale-data, and the scan verdict is FAIL until a later scan refreshes it:
# yesterday's CVE list can't find today's CVE. Nothing is stamped as done, so the next scan
# tries again. SCAN_ALLOW_STALE_DATA=1 accepts the old list for one run; the verdict still names it.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
RESULTS_DIR="${SCAN_RESULTS_DIR:-$PROJECT_ROOT/.gatekit/records/scan-latest}"
STATE_DIR="${SCAN_STATE_DIR:-$PROJECT_ROOT/.gatekit/.state}"
STAMP="$STATE_DIR/scan-data-fetched"
STALE="$RESULTS_DIR/stale-data"
# shellcheck source=tool-runner.sh
. "$SCRIPT_DIR/tool-runner.sh"

TODAY="$(date +%F)"
mkdir -p "$RESULTS_DIR" "$STATE_DIR"

if [ "$(cat "$STAMP" 2>/dev/null)" = "$TODAY" ]; then
  rm -f "$STALE"
  echo "[data] CVE lists and virus signatures already refreshed today"
  exit 0
fi

echo "[data] first scan today — downloading the latest CVE lists and virus signatures"
KIND=stale; [ "${SCAN_ALLOW_STALE_DATA:-0}" = 1 ] && KIND=accepted
LOG="$RESULTS_DIR/refresh-data.log"; : > "$LOG"
: > "$STALE.tmp"
tried=0; failed=0

# refresh NAME BINARY WHAT COMMAND... — run COMMAND; record NAME as stale if it fails.
refresh() {
  local name="$1" bin="$2" what="$3"; shift 3
  have_tool "$bin" || { echo "[data] $name: not available here, nothing to refresh"; return 0; }
  tried=$((tried + 1))
  echo "── $name: $*" >> "$LOG"
  if "$@" >> "$LOG" 2>&1; then
    echo "[data] $name: $what refreshed"
  else
    echo "[data] $name: FAILED to refresh its $what — $(tail -1 "$LOG")"
    echo "$name $KIND" >> "$STALE.tmp"; failed=$((failed + 1))
  fi
}

# ClamAV: when freshclam can't run (a system freshclam service often holds the lock), signatures
# that are at most a day old are still today's.
clamav_refresh() {
  tool_freshclam && return 0
  local age; age="$(clamav_age_from "$(tool_clamscan "$PROJECT_ROOT" --version 2>/dev/null | head -1)" || echo "")"
  [ -n "$age" ] && [ "$age" -le 1 ] && { echo "freshclam failed, but the signatures are $age day(s) old"; return 0; }
  return 1
}

refresh grype  grype    "CVE list"         tool_grype db update
refresh trivy  trivy    "CVE list"         tool_trivy image --download-db-only
refresh clamav clamscan "virus signatures" clamav_refresh

if [ "$failed" -eq 0 ]; then
  rm -f "$STALE" "$STALE.tmp"
  [ "$tried" -gt 0 ] && echo "$TODAY" > "$STAMP"
  exit 0
fi

mv -f "$STALE.tmp" "$STALE"
echo "[data] $failed of $tried could not be refreshed. Details: $LOG"
if [ "$KIND" = accepted ]; then
  echo "[data] SCAN_ALLOW_STALE_DATA=1 — continuing on the old data. Do not file this run as a clean scan."
  exit 0
fi
echo "[data] The scan will run, but its verdict is FAIL: an old CVE list can't find a new CVE."
echo "[data]   Check your internet connection and run make scans again."
echo "[data]   Accept the risk for one run:  SCAN_ALLOW_STALE_DATA=1 make scans"
exit 1
