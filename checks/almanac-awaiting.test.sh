#!/usr/bin/env bash
set -euo pipefail

# Runs checks/almanac-awaiting once per scenario against .awaiting-<repo> files in a temp directory.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'chmod -R u+rw "$TMP"; rm -rf "$TMP"' EXIT

# 2026-11-11T12:00:00Z
export CHECK_NOW=1794398400
export ALMANAC_WORK_LOG_DIR="$TMP"
export ALMANAC_WORK_REPOS="brineworks pickleclaw"

fails=0
check() {
  local name=$1 want=$2 got=$3
  if [ "$want" = "$got" ]; then
    echo "ok   $name"
  else
    echo "FAIL $name: want [$want] got [$got]"
    fails=$((fails + 1))
  fi
}

run_check() {
  rc=0
  out=$("$here/almanac-awaiting" 2>&1) || rc=$?
}

# awaiting <repo> [<number> <latest comment time>]... writes the file the wrapper would.
awaiting() {
  local repo=$1
  shift
  local reports='[]'
  while [ $# -gt 0 ]; do
    reports=$(jq -c --argjson n "$1" --arg at "$2" \
      '. + [{number: $n, url: "https://github.com/technicalpickles/x/issues/\($n)", latest_comment_at: $at}]' <<<"$reports")
    shift 2
  done
  jq -n --arg repo "$repo" --argjson reports "$reports" \
    '{repo: $repo, checked_at: 1794310000, count: ($reports | length), reports: $reports}' >"$TMP/.awaiting-$repo"
}

reset() { rm -rf "$TMP"/.awaiting-*; }

reset
awaiting brineworks
awaiting pickleclaw
run_check
check "nothing waiting" "0 ALMANAC-AWAITING OK - brineworks 0 waiting; pickleclaw 0 waiting | brineworks=0 pickleclaw=0" "$rc $out"

awaiting brineworks 12 2026-11-10T09:00:00Z 15 2026-11-11T09:30:00Z
run_check
check "one repo waiting names issues and hours" \
  "1 ALMANAC-AWAITING WARNING - brineworks 2 waiting (#12 27h, #15 2h) | brineworks=2 pickleclaw=0" "$rc $out"

awaiting pickleclaw 4 2026-11-09T12:00:00Z
run_check
check "both repos waiting" \
  "1 ALMANAC-AWAITING WARNING - brineworks 2 waiting (#12 27h, #15 2h); pickleclaw 1 waiting (#4 48h) | brineworks=2 pickleclaw=1" "$rc $out"

reset
awaiting brineworks
run_check
check "missing file is not an alert" "0 ALMANAC-AWAITING OK - brineworks 0 waiting; pickleclaw not reported yet | brineworks=0" "$rc $out"

reset
run_check
check "no files at all" "0 ALMANAC-AWAITING OK - brineworks not reported yet; pickleclaw not reported yet" "$rc $out"

awaiting brineworks 12 2026-11-11T13:00:00Z
run_check
check "future comment clamps to 0h" "1 ALMANAC-AWAITING WARNING - brineworks 1 waiting (#12 0h) | brineworks=1" "$rc $out"

printf 'not json' >"$TMP/.awaiting-pickleclaw"
run_check
check "unreadable outranks waiting" "3 ALMANAC-AWAITING UNKNOWN - pickleclaw awaiting file unreadable | brineworks=1" "$rc $out"

printf '{"count": 2, "reports": []}' >"$TMP/.awaiting-pickleclaw"
run_check
check "count mismatch is unreadable" "3 ALMANAC-AWAITING UNKNOWN - pickleclaw awaiting file unreadable" "$rc ${out%% |*}"

if [ "$fails" -ne 0 ]; then
  echo "$fails case(s) failed" >&2
  exit 1
fi
