#!/usr/bin/env bash
set -euo pipefail

# Runs checks/almanac-work-age once per scenario against marker files in a temp directory.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'chmod -R u+rw "$TMP"; rm -rf "$TMP"' EXIT

export CHECK_NOW=1794326400
export ALMANAC_WORK_LOG_DIR="$TMP"
export ALMANAC_WORK_REPOS="brineworks pickleclaw"
export ALMANAC_WORK_WARN=21600
export ALMANAC_WORK_CRIT=43200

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
  out=$("$here/almanac-work-age" 2>&1) || rc=$?
}

# mark <repo> <age in seconds>
mark() { printf '%s' "$((CHECK_NOW - $2))" >"$TMP/.last-ok-$1"; }

reset() { rm -f "$TMP"/.last-ok-*; }

reset
mark brineworks 600
mark pickleclaw 600
run_check
check "both fresh" "0 ALMANAC-WORK OK - brineworks 600s, pickleclaw 600s | brineworks=600s;21600;43200 pickleclaw=600s;21600;43200" "$rc $out"

mark brineworks 21599
run_check
check "one second under warn" "0 ALMANAC-WORK OK - brineworks 21599s, pickleclaw 600s" "$rc ${out%% |*}"

mark brineworks 21600
run_check
check "brineworks at warn" "1 ALMANAC-WORK WARNING - brineworks last ok 21600s ago, limit 21600s | brineworks=21600s;21600;43200 pickleclaw=600s;21600;43200" "$rc $out"

mark brineworks 600
mark pickleclaw 43200
run_check
check "pickleclaw at crit" "2 ALMANAC-WORK CRITICAL - pickleclaw last ok 43200s ago, limit 43200s | brineworks=600s;21600;43200 pickleclaw=43200s;21600;43200" "$rc $out"

mark brineworks 30000
mark pickleclaw 50000
run_check
check "critical and warning: names critical" "2 ALMANAC-WORK CRITICAL - pickleclaw last ok 50000s ago, limit 43200s" "$rc ${out%% |*}"

mark brineworks 50000
mark pickleclaw 30000
run_check
check "critical first in order, warning second" "2 ALMANAC-WORK CRITICAL - brineworks last ok 50000s ago, limit 43200s" "$rc ${out%% |*}"

mark brineworks 600
rm -f "$TMP/.last-ok-pickleclaw"
run_check
check "missing marker" "2 ALMANAC-WORK CRITICAL - pickleclaw has no ok tick recorded | brineworks=600s;21600;43200" "$rc $out"

reset
run_check
check "no markers at all" "2 ALMANAC-WORK CRITICAL - brineworks has no ok tick recorded" "$rc $out"

mark pickleclaw 600
printf 'abc' >"$TMP/.last-ok-brineworks"
run_check
check "not a number" "3 ALMANAC-WORK UNKNOWN - brineworks marker is not a timestamp | pickleclaw=600s;21600;43200" "$rc $out"

: >"$TMP/.last-ok-brineworks"
run_check
check "empty marker" "3 ALMANAC-WORK UNKNOWN - brineworks marker is not a timestamp" "$rc ${out%% |*}"

printf '%s' "$((CHECK_NOW + 100))" >"$TMP/.last-ok-brineworks"
run_check
check "future marker clamps to 0" "0 ALMANAC-WORK OK - brineworks 0s, pickleclaw 600s | brineworks=0s;21600;43200 pickleclaw=600s;21600;43200" "$rc $out"

mark brineworks 50000
printf 'abc' >"$TMP/.last-ok-pickleclaw"
run_check
check "critical outranks unknown" "2 ALMANAC-WORK CRITICAL - brineworks last ok 50000s ago, limit 43200s" "$rc ${out%% |*}"

mark brineworks 30000
run_check
check "unknown outranks warning" "3 ALMANAC-WORK UNKNOWN - pickleclaw marker is not a timestamp" "$rc ${out%% |*}"

reset
export ALMANAC_WORK_REPOS="solo"
mark solo 100
run_check
check "custom repo list" "0 ALMANAC-WORK OK - solo 100s | solo=100s;21600;43200" "$rc $out"

if [ "$fails" -ne 0 ]; then
  echo "$fails case(s) failed" >&2
  exit 1
fi
