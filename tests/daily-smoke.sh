#!/usr/bin/env bash
# daily-smoke.sh — the first `make scans` of a new day refreshes everything; later ones don't.
#
# Uses fake grype / trivy / freshclam / curl and a fake rule-set download, so it needs no
# network and no Docker. Proves:
#   - first scan of the day: asks GitHub for a new gatekit release, updates the grype and trivy
#     CVE lists and the ClamAV signatures, and fetches the security rule sets
#   - a second scan the same day does none of that again
#   - the next day (the Monday-morning case) it all happens again
#   - a CVE list that can't be refreshed makes the scan verdict FAIL and is tried again next scan
#   - a rule-set fetch that fails only warns: the scan still runs, and is tried again next scan
set -uo pipefail
KIT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail() { echo "DAILY SMOKE FAIL: $*"; exit 1; }
pass() { echo "  ok: $*"; }

cd "$T"
git init -q -b main; git config user.email daily@example.invalid; git config user.name daily
mkdir -p backend && echo '{"name":"b","scripts":{"test":"true"}}' > backend/package.json
cp -R "$KIT/.gatekit" .gatekit; rm -rf .gatekit/records .gatekit/.state
printf 'APPS: backend\nTEST_COMMAND: true\nBASE_BRANCH: main\nTRACKER_MCP:\n' > .gatekit/config.yaml
printf 'include .gatekit/Makefile.gatekit\n' > Makefile
printf '.gatekit/.state/\n.gatekit/records/*/scan/\n' > .gitignore

# The fake rule-set download: records that it ran; fails when FAKE_FRAMEWORKS_FAIL=1.
cat > .gatekit/gate/refresh-frameworks.sh <<'FAKE'
#!/usr/bin/env bash
echo frameworks >> "$CALLS"
[ "${FAKE_FRAMEWORKS_FAIL:-0}" = 1 ] && { echo "  could not reach the source"; exit 1; }
exit 0
FAKE
git add -A && git commit -qm base
git checkout -qb feature/x

# Fake tools. Each records how it was called.
mkdir -p bin
for t in grype trivy freshclam; do
  cat > "bin/$t" <<FAKE
#!/usr/bin/env bash
echo "$t \$*" >> "\$CALLS"
[ "\${FAKE_FAIL:-}" = "$t" ] && { echo "$t: network unreachable" >&2; exit 1; }
exit 0
FAKE
done
cat > bin/clamscan <<'FAKE'
#!/usr/bin/env bash
for a in "$@"; do [ "$a" = --version ] && { echo "ClamAV 9.9.9/1/$(date -d '3 days ago' '+%a %b %d %T %Y' 2>/dev/null || date -v-3d '+%a %b %d %T %Y')"; exit 0; }; done
printf '\n----------- SCAN SUMMARY -----------\nInfected files: 0\n'
FAKE
# GitHub says the newest release is the one installed, so nothing is downloaded.
cat > bin/curl <<'FAKE'
#!/usr/bin/env bash
echo "curl $*" >> "$CALLS"
printf '{\n  "tag_name": "v%s"\n}\n' "$(sed -nE 's/^version:[[:space:]]*//p' .gatekit/VERSION)"
FAKE
chmod +x bin/*
export PATH="$T/bin:$PATH" CALLS="$T/calls" SCAN_ENGINE=native
unset GATEKIT_NO_UPDATE

calls()  { grep -c -e "$1" "$CALLS" 2>/dev/null || true; }
scan()   { : > "$CALLS"; make scans > "$T/out" 2>&1; }
verdict() { grep '^Scan: ' "$T/out" | tail -1; }
yesterday() {   # make every "today" stamp read as yesterday's
  local y; y="$(date -d yesterday +%F 2>/dev/null || date -v-1d +%F)"
  for f in .gatekit/.state/*; do
    case "$(cat "$f" 2>/dev/null)" in ????-??-??) echo "$y" > "$f" ;; esac
  done
}
expect_refresh() {   # expect_refresh LABEL — everything was fetched exactly once
  [ "$(calls 'curl .*releases/latest')" = 1 ] || fail "$1: should ask GitHub for the newest gatekit release once (calls: $(tr '\n' '|' < "$CALLS"))"
  [ "$(calls '^grype db update')" = 1 ]       || fail "$1: should update the grype CVE list once (calls: $(tr '\n' '|' < "$CALLS"))"
  [ "$(calls '^trivy .*--download-db-only')" = 1 ] || fail "$1: should update the trivy CVE list once (calls: $(tr '\n' '|' < "$CALLS"))"
  [ "$(calls '^freshclam')" = 1 ]             || fail "$1: should refresh the ClamAV signatures once (calls: $(tr '\n' '|' < "$CALLS"))"
  [ "$(calls '^frameworks')" = 1 ]            || fail "$1: should fetch the security rule sets once (calls: $(tr '\n' '|' < "$CALLS"))"
}

echo "── first scan of the day"
scan
expect_refresh "first scan"
pass "first scan: release check, grype + trivy CVE lists, ClamAV signatures, rule sets"
verdict | grep -q 'not refreshed today' && fail "a successful refresh must not be reported as stale: $(verdict)"
pass "verdict does not mention stale CVE lists"

echo "── second scan, same day"
scan
for p in 'releases/latest' '^grype db update' '--download-db-only' '^freshclam' '^frameworks'; do
  [ "$(calls "$p")" = 0 ] || fail "second scan the same day fetched again ($p): $(tr '\n' '|' < "$CALLS")"
done
pass "second scan the same day fetches nothing again"

echo "── first scan the next day (a release check was made minutes ago, but yesterday)"
yesterday
scan
expect_refresh "next day"
pass "a new day refreshes everything again, even inside the 6-hour release-check window"

echo "── a CVE list that can't be refreshed"
yesterday
: > "$CALLS"; FAKE_FAIL=grype make scans > "$T/out" 2>&1; rc=$?
[ "$rc" -ne 0 ] || fail "scan should exit non-zero when a CVE list could not be refreshed"
verdict | grep -q '^Scan: FAIL' || fail "verdict should be FAIL: $(verdict)"
verdict | grep -q 'not refreshed today:.*grype' || fail "verdict should name grype as not refreshed: $(verdict)"
verdict | grep -q 'not refreshed today:.*trivy' && fail "trivy refreshed fine and must not be named: $(verdict)"
pass "verdict is FAIL and names grype: $(verdict | cut -c1-110)"
scan
[ "$(calls '^grype db update')" = 1 ] || fail "the next scan should try the grype refresh again"
verdict | grep -q 'not refreshed today' && fail "after a successful retry the stale note should be gone: $(verdict)"
pass "the next scan tries again, and the stale note clears"

echo "── accepting an old CVE list on purpose"
yesterday
: > "$CALLS"; FAKE_FAIL=trivy SCAN_ALLOW_STALE_DATA=1 make scans > "$T/out" 2>&1
verdict | grep -q 'not refreshed today, accepted:.*trivy' || fail "an accepted stale list should still be named: $(verdict)"
verdict | grep -q 'not refreshed today:' && fail "an accepted stale list should not block: $(verdict)"
pass "SCAN_ALLOW_STALE_DATA=1 names it in the verdict without blocking on it"

echo "── rule sets that can't be fetched"
yesterday
: > "$CALLS"; FAKE_FRAMEWORKS_FAIL=1 make scans > "$T/out" 2>&1
grep -q "couldn't fetch today's security rule sets" "$T/out" || fail "should warn that the rule sets could not be fetched: $(tail -5 "$T/out")"
grep -q '^Scan: ' "$T/out" || fail "the scan should still run when the rule sets can't be fetched"
[ "$(cat .gatekit/.state/frameworks-fetched 2>/dev/null)" != "$(date +%F)" ] || fail "a failed fetch must not be stamped as done"
pass "warns, still scans, and does not stamp the fetch as done"
scan
[ "$(calls '^frameworks')" = 1 ] || fail "the next scan should try the rule sets again"
pass "the next scan tries the rule sets again"

[ -z "$(git status --porcelain | grep -v '^??')" ] || fail "scans left uncommitted changes: $(git status --porcelain)"
pass "tree clean"
echo "DAILY SMOKE PASS"
