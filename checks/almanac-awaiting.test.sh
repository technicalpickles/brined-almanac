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

# task: _get <uuid or prefix>.status prints $TMP/tasks/<uuid>, or nothing for an unknown task, as the real
# one does. TASK_RC makes every call fail.
mkdir -p "$TMP/bin" "$TMP/tasks"
cat >"$TMP/bin/task" <<STUB
#!/usr/bin/env bash
[ "\${TASK_RC:-0}" = 0 ] || exit "\$TASK_RC"
for a in "\$@"; do
  # A uuid prefix finds the task, as it does in taskwarrior.
  case \$a in *.status) cat "$TMP/tasks/\${a%.status}"* 2>/dev/null || true ;; esac
done
STUB
chmod +x "$TMP/bin/task"
export PATH="$TMP/bin:$PATH"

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

# awaiting <repo> [<number> <latest comment time> <hold task or ->]... writes the file the wrapper would.
awaiting() {
  local repo=$1
  shift
  local reports='[]'
  while [ $# -gt 0 ]; do
    reports=$(jq -c --argjson n "$1" --arg at "$2" --arg hold "$3" \
      '. + [{number: $n, url: "https://github.com/technicalpickles/x/issues/\($n)", latest_comment_at: $at,
             hold: (if $hold == "-" then null else $hold end)}]' <<<"$reports")
    shift 3
  done
  jq -n --arg repo "$repo" --argjson reports "$reports" \
    '{repo: $repo, checked_at: 1794310000, count: ($reports | length), reports: $reports}' >"$TMP/.awaiting-$repo"
}

reset() {
  rm -rf "$TMP"/.awaiting-* "$TMP"/tasks/*
  unset TASK_RC
}

# status <uuid> <status> sets what the task stub reports.
status() { printf '%s\n' "$2" >"$TMP/tasks/$1"; }

reset
awaiting brineworks
awaiting pickleclaw
run_check
check "nothing waiting" "0 ALMANAC-AWAITING OK - brineworks 0 waiting; pickleclaw 0 waiting | brineworks=0 pickleclaw=0" "$rc $out"

awaiting brineworks 12 2026-11-10T09:00:00Z - 15 2026-11-11T09:30:00Z -
run_check
check "one repo waiting names issues and hours" \
  "1 ALMANAC-AWAITING WARNING - brineworks 2 waiting (#12 27h, #15 2h) | brineworks=2 pickleclaw=0" "$rc $out"

awaiting pickleclaw 4 2026-11-09T12:00:00Z -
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

awaiting brineworks 12 2026-11-11T13:00:00Z -
run_check
check "future comment clamps to 0h" "1 ALMANAC-AWAITING WARNING - brineworks 1 waiting (#12 0h) | brineworks=1" "$rc $out"

printf 'not json' >"$TMP/.awaiting-pickleclaw"
run_check
check "unreadable outranks waiting" "3 ALMANAC-AWAITING UNKNOWN - pickleclaw awaiting file unreadable | brineworks=1" "$rc $out"

printf '{"count": 2, "reports": []}' >"$TMP/.awaiting-pickleclaw"
run_check
check "count mismatch is unreadable" "3 ALMANAC-AWAITING UNKNOWN - pickleclaw awaiting file unreadable" "$rc ${out%% |*}"

# A report held on an open task waits on the task, not on Josh.
reset
H1=11111111-1111-1111-1111-111111111111
H2=22222222-2222-2222-2222-222222222222
H3=33333333-3333-3333-3333-333333333333
status $H1 pending
status $H2 waiting
awaiting brineworks 12 2026-11-10T09:00:00Z $H1 15 2026-11-11T09:30:00Z $H2
awaiting pickleclaw
run_check
check "held on open tasks is OK" "0 ALMANAC-AWAITING OK - brineworks 0 waiting, 2 held; pickleclaw 0 waiting | brineworks=0 pickleclaw=0" "$rc $out"

# Once the hold task is done the report is Josh's to close; an unknown task can't be trusted as a hold.
status $H2 completed
awaiting pickleclaw 4 2026-11-09T12:00:00Z $H3 7 2026-11-11T10:00:00Z -
run_check
check "done or unknown hold surfaces" \
  "1 ALMANAC-AWAITING WARNING - brineworks 1 waiting (#15 2h hold 22222222 completed), 1 held; pickleclaw 2 waiting (#4 48h hold 33333333 not found, #7 2h) | brineworks=1 pickleclaw=2" "$rc $out"

status $H1 deleted
awaiting brineworks 12 2026-11-10T09:00:00Z ${H1:0:8}
awaiting pickleclaw
run_check
check "short uuid hold, deleted" "1 ALMANAC-AWAITING WARNING - brineworks 1 waiting (#12 27h hold 11111111 deleted) | brineworks=1 pickleclaw=0" "$rc $out"

export TASK_RC=1
run_check
check "task failing is unknown" "3 ALMANAC-AWAITING UNKNOWN - brineworks task lookup failed | pickleclaw=0" "$rc $out"

if [ "$fails" -ne 0 ]; then
  echo "$fails case(s) failed" >&2
  exit 1
fi
