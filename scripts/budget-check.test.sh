#!/usr/bin/env bash
set -euo pipefail

# Runs scripts/budget-check against fixture configs and transcript dirs, at fixed times.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$here/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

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

# written FILE MINUTES NOW: give FILE an mtime MINUTES before NOW (ISO 8601).
written() {
  mkdir -p "$(dirname "$1")"
  touch "$1"
  python3 -c 'import os,sys; from datetime import datetime
t = datetime.fromisoformat(sys.argv[3]).timestamp() - float(sys.argv[2]) * 60
os.utime(sys.argv[1], (t, t))' "$1" "$2" "$3"
}

# decide CONFIG NOW: prints "decision window" from the JSON, or "rc=N" when it fails.
decide() {
  local out rc=0
  out=$("$here/budget-check" --config "$1" --transcripts "$TMP/t" --now "$2" 2>"$TMP/err") || rc=$?
  if [ "$rc" -ne 0 ]; then echo "rc=$rc"; return; fi
  jq -r '"\(.decision) \(.window)"' <<<"$out"
}

reset() { rm -rf "$TMP/t"; mkdir -p "$TMP/t"; }

check "committed-config-valid" "0" "$("$here/budget-check" --check --config "$repo_root/budget.toml" >/dev/null 2>&1; echo $?)"

conf="$repo_root/budget.toml"
# 2026-12-07 is a Monday. -05:00 is US Eastern standard time.
noon=2026-12-07T12:00:00-05:00
night=2026-12-07T03:00:00-05:00

reset
written "$TMP/t/proj/a.jsonl" 10 "$noon"
check "day-recent-skips" "skip 07-24" "$(decide "$conf" "$noon")"

reset
written "$TMP/t/proj/a.jsonl" 40 "$noon"
written "$TMP/t/proj/deep/b.jsonl" 31 "$noon"
check "day-idle-runs" "run 07-24" "$(decide "$conf" "$noon")"

reset
written "$TMP/t/old.jsonl" 300 "$noon"
written "$TMP/t/x/y/new.jsonl" 2 "$noon"
check "newest-nested-file-counts" "skip 07-24" "$(decide "$conf" "$noon")"

reset
written "$TMP/t/a.jsonl" 10 "$night"
check "night-10m-runs" "run 00-07" "$(decide "$conf" "$night")"

reset
written "$TMP/t/a.jsonl" 2 "$night"
check "night-2m-skips" "skip 00-07" "$(decide "$conf" "$night")"

reset
written "$TMP/t/a.txt" 1 "$noon"
out=$("$here/budget-check" --config "$conf" --transcripts "$TMP/t" --now "$noon")
check "no-transcripts-runs" "run null" "$(jq -r '"\(.decision) \(.idle_minutes)"' <<<"$out")"

# Boundary: 07:00 belongs to the day window, 06:59 to the night one.
reset
written "$TMP/t/a.jsonl" 10 2026-12-07T07:00:00-05:00
check "07:00-is-day" "skip 07-24" "$(decide "$conf" 2026-12-07T07:00:00-05:00)"
check "06:59-is-night" "run 00-07" "$(decide "$conf" 2026-12-07T06:59:00-05:00)"

cat >"$TMP/weekend.toml" <<'TOML'
timezone = "America/New_York"
[[window]]
hours = "10-14"
days = ["sat", "sun"]
idle_minutes = 60
[[window]]
hours = "23-07"
idle_minutes = 5
[[window]]
hours = "07-23"
idle_minutes = 30
TOML
# 2026-12-12 is a Saturday.
reset
written "$TMP/t/a.jsonl" 45 2026-12-12T11:00:00-05:00
check "days-window-first-match" "skip 10-14 sat,sun" "$(decide "$TMP/weekend.toml" 2026-12-12T11:00:00-05:00)"
reset
written "$TMP/t/a.jsonl" 45 2026-12-07T11:00:00-05:00
check "days-window-weekday-falls-through" "run 07-23" "$(decide "$TMP/weekend.toml" 2026-12-07T11:00:00-05:00)"
reset
written "$TMP/t/a.jsonl" 10 2026-12-07T23:30:00-05:00
check "wrap-midnight" "run 23-07" "$(decide "$TMP/weekend.toml" 2026-12-07T23:30:00-05:00)"

bad() {
  printf '%s\n' "$2" >"$TMP/bad.toml"
  local rc=0
  "$here/budget-check" --check --config "$TMP/bad.toml" >/dev/null 2>"$TMP/err" || rc=$?
  check "$1" "2 1" "$rc $(grep -c "$3" "$TMP/err" || true)"
}
bad "gap-fails" $'timezone = "UTC"\n[[window]]\nhours = "07-24"\nidle_minutes = 30' "no window covers"
bad "bad-zone-fails" $'timezone = "Mars/Base"\n[[window]]\nhours = "00-24"\nidle_minutes = 5' "IANA"
bad "bad-hours-fails" $'timezone = "UTC"\n[[window]]\nhours = "7-25"\nidle_minutes = 5' "hours"
bad "unknown-key-fails" $'timezone = "UTC"\n[[window]]\nhours = "00-24"\nidle_minute = 5' "unknown keys"
bad "bad-day-fails" $'timezone = "UTC"\n[[window]]\nhours = "00-24"\ndays = ["monday"]\nidle_minutes = 5' "days"
bad "not-toml-fails" 'timezone = ' "bad.toml"

[ "$fails" -eq 0 ] || exit 1
