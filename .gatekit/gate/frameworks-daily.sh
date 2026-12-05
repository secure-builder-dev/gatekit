#!/usr/bin/env bash
# frameworks-daily.sh — fetch the latest security rule sets, at most once a day per machine.
#
# Run by the first `make scans` of the day, and by the gate if no scan has fetched them today.
# New editions are committed on your branch as "gatekit: security rule sets updated".
#
# Exit: 0 = fetched today · 1 = a source could not be fetched. A failed fetch is not stamped as
# done, so the next run tries again.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../lib/common.sh"

STATE="$GK_DIR/.state"; mkdir -p "$STATE"
STAMP="$STATE/frameworks-fetched"
[ "$(cat "$STAMP" 2>/dev/null)" = "$(date +%F)" ] && exit 0

gk_say "fetching the latest security rule sets (once a day)"
bash "$HERE/refresh-frameworks.sh" --adopt > "$STATE/frameworks-refresh.log" 2>&1; rc=$?

# A source that did download is kept even when another failed, so commit whatever changed.
if [ -n "$(git status --porcelain -- .gatekit/frameworks)" ]; then
  git add -- .gatekit/frameworks && git commit -q -m "gatekit: security rule sets updated" -- .gatekit/frameworks \
    && gk_say "rule sets changed since last run — committed the new editions"
fi

if [ "$rc" -ne 0 ]; then
  sed 's/^/  /' "$STATE/frameworks-refresh.log" | tail -15
  exit 1
fi
date +%F > "$STAMP"
