#!/usr/bin/env bash
set -euo pipefail

# Runs the real `backup` command from compose.prod.yaml with stub date, pg_dump and sleep and a temp
# directory for /backups, so no store is touched. The sleep stub reads $TMP/clock one line at a time:
# each line is the date the clock shows after that sleep, and the run ends when the lines run out.
# A line of "-" leaves the date alone. PG_FAIL makes pg_dump fail.

cd "$(dirname "${BASH_SOURCE[0]}")/.."

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/backups"

# compose escapes $ as $$; the loop reads /backups, so point it at the temp directory.
yq -r '.services.backup.command[2]' compose.prod.yaml | sed -e 's/\$\$/$/g' -e "s#/backups#$TMP/backups#g" >"$TMP/loop.sh"

cat >"$TMP/bin/date" <<STUB
#!/bin/sh
cat "$TMP/today"
STUB
cat >"$TMP/bin/pg_dump" <<STUB
#!/bin/sh
[ -z "\${PG_FAIL:-}" ] || { echo "pg_dump: connection refused" >&2; exit 1; }
echo "dump of \$(cat "$TMP/today")"
STUB
cat >"$TMP/bin/sleep" <<STUB
#!/bin/sh
echo "\$1" >>"$TMP/sleeps"
next=\$(head -n 1 "$TMP/clock")
[ -n "\$next" ] || exit 99
sed -i.bak 1d "$TMP/clock"; rm -f "$TMP/clock.bak"
[ "\$next" = - ] || echo "\$next" >"$TMP/today"
STUB
chmod +x "$TMP/bin/"*

# run <start date> <clock lines...>: prints the loop's exit code.
run() {
  echo "$1" >"$TMP/today"
  shift
  : >"$TMP/sleeps"
  printf '%s\n' "$@" >"$TMP/clock"
  local rc=0
  PATH="$TMP/bin:$PATH" sh -ec "$(cat "$TMP/loop.sh")" >"$TMP/out" 2>"$TMP/err" || rc=$?
  echo "$rc"
}

fails=0
check() {
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: want [$2] got [$3]"; fails=$((fails + 1)); fi
}
names() { find "$TMP/backups" -name "$1" -exec basename {} \; | sort | tr '\n' ' '; }
dumps() { names 'almanac-*.sql'; }
hidden() { names '.*.tmp'; }

# 99 is the sleep stub running out of clock, so the loop itself kept going.
check "first start dumps today" "99 almanac-2026-12-01.sql " "$(run 2026-12-01 - - | tr '\n' ' ')$(dumps)"
check "first start waits 60s between wakes" "60 60 60 " "$(tr '\n' ' ' <"$TMP/sleeps")"
check "three wakes the same day wrote once" "1" "$(grep -c 'backup: wrote' "$TMP/out")"
check "the dump holds the day's data" "dump of 2026-12-01" "$(cat "$TMP/backups/almanac-2026-12-01.sql")"
check "no temp file left" "" "$(hidden)"

: >"$TMP/backups/almanac-2026-12-01.sql"
check "restart same day, not due" "99 almanac-2026-12-01.sql " "$(run 2026-12-01 - | tr '\n' ' ')$(dumps)"
check "not due leaves the file alone" "0" "$(wc -c <"$TMP/backups/almanac-2026-12-01.sql" | tr -d ' ')"

# The clock jumps a week, as after a long sleep: one dump, within the wake.
check "clock jumps, due" "99 almanac-2026-12-01.sql almanac-2026-12-08.sql " "$(run 2026-12-01 2026-12-08 - | tr '\n' ' ')$(dumps)"

rm -f "$TMP"/backups/almanac-*.sql
check "pg_dump failing exits non-zero" "1" "$(PG_FAIL=1 run 2026-12-01 - -)"
check "pg_dump failing says why" "pg_dump: connection refused" "$(cat "$TMP/err")"
check "pg_dump failing leaves no dump" "" "$(dumps)"
check "pg_dump failing never reaches sleep" "" "$(cat "$TMP/sleeps")"
check "after the failure a retry dumps" "99 almanac-2026-12-01.sql " "$(run 2026-12-01 - | tr '\n' ' ')$(dumps)"

# Prune: 14 day old dumps go, a pinned- file and a recent dump stay.
rm -f "$TMP"/backups/almanac-*.sql
: >"$TMP/backups/almanac-2020-01-01.sql" && touch -t 202001010000 "$TMP/backups/almanac-2020-01-01.sql"
: >"$TMP/backups/pinned-pre-migration-2020-01-01.sql" && touch -t 202001010000 "$TMP/backups/pinned-pre-migration-2020-01-01.sql"
: >"$TMP/backups/almanac-2026-11-30.sql"
run 2026-12-01 - >/dev/null
check "prune keeps recent and pinned, drops old" "almanac-2026-11-30.sql almanac-2026-12-01.sql pinned-pre-migration-2020-01-01.sql " "$(names '*.sql')"

exit $((fails > 0))
