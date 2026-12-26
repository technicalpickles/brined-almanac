#!/usr/bin/env bash
set -euo pipefail

# Runs scripts/restore with a stub docker on a temp PATH, so no store is touched. The stub appends
# each call's argv to $TMP/calls.log, and each case checks the exit code, stderr and what reached
# docker, in what order.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin"
LOG=$TMP/calls.log
ALL=$TMP/all-calls.log

# The stub's answers come from env vars: DB_ID is the running db's id (empty: no db running), RUNS,
# MIG, FIRST (epoch) and FIRST_AT the restored store's facts, and DUMP_SEQ the run_seq the dump
# carried. The facts query reports run_seq at now only when a setval call reached the stub this
# run and SETVAL_NOOP is unset. STOP_FAIL, PSQL_FAIL and SETVAL_FAIL make that call fail. NO_DB says
# the database does not exist and LOOKUP_FAIL fails that question; DUMP_FAIL fails pg_dump halfway,
# and DUMP_CUT has it exit 0 with no trailer.
cat >"$TMP/bin/docker" <<STUB
#!/usr/bin/env bash
line="docker \$(printf '%s ' "\$@" | tr '\n' ' ')"
echo "\$line" >>"$LOG"
echo "\$line" >>"$ALL"
case "\$line" in
  *" stop almanac backup "*) [ -z "\${STOP_FAIL:-}" ] || { echo "stub: stop failed" >&2; exit 1; } ;;
  *" ps -q --status running db "*) [ -z "\${DB_ID-db123}" ] || echo "\${DB_ID-db123}" ;;
  *" psql "*"from pg_database"*)
    [ -z "\${LOOKUP_FAIL:-}" ] || { echo "stub: lookup failed" >&2; exit 2; }
    [ -n "\${NO_DB:-}" ] || echo 1 ;;
  *" pg_dump "*)
    echo "THE STORE BEFORE"
    [ -z "\${DUMP_FAIL:-}" ] || { echo "stub: pg_dump failed" >&2; exit 1; }
    [ -n "\${DUMP_CUT:-}" ] || printf -- '--\n-- PostgreSQL database dump complete\n--\n' ;;
  *" psql "*" -q -1 "*)
    cat >/dev/null
    echo "RESULT-TABLE"
    [ -z "\${PSQL_FAIL:-}" ] || { echo "stub: ERROR:  relation already exists" >&2; exit 3; } ;;
  *"setval"*) [ -z "\${SETVAL_FAIL:-}" ] || { echo "stub: setval failed" >&2; exit 3; }; echo "RESULT-TABLE" ;;
  *"select (select count(*) from runs)"*)
    seq=\${DUMP_SEQ:-5}
    if grep -q setval "$LOG" && [ -z "\${SETVAL_NOOP:-}" ]; then seq=\$(date +%s); fi
    echo "\${RUNS:-3}|\$seq|\${MIG:-5}|\${FIRST:-$(($(date +%s) - 86400 * 400))}|\${FIRST_AT:-2025-11-01 00:00:00 UTC}" ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker"
export PATH="$TMP/bin:$PATH"
# The default state dirs are under HOME, so the real ones are never looked at.
export HOME=$TMP/home
RUST_DEFAULT=$HOME/.local/share/brined-almanac
mkdir -p "$RUST_DEFAULT/backups"

STATE=$TMP/state
mkdir -p "$STATE/backups"
export BRINED_ALMANAC_STATE=$STATE

# Dumps written on 2026-12-01; the volume was lost on 2026-12-09.
D=$TMP/dumps
mkdir -p "$D"
trailer=$'--\n-- PostgreSQL database dump complete\n--\n\n\\unrestrict abc\n\n'
printf 'CREATE TABLE runs ();\n%s' "$trailer" >"$D/almanac-2026-12-01.sql"
printf 'CREATE TABLE runs ();\nALTER TABLE ONLY public.runs\n' >"$D/cut.sql"
: >"$D/empty.sql"
# A dump that ends its own transaction, and one whose COPY rows and function body only look like it.
printf 'CREATE TABLE runs ();\nCOMMIT;\nDROP TABLE runs;\n%s' "$trailer" >"$D/txn.sql"
printf 'CREATE FUNCTION f() RETURNS void LANGUAGE plpgsql AS $$\nBEGIN\nEND;\n$$;\nCOPY public.t (a) FROM stdin;\ncommit message\nRollback\n\\.\n%s' "$trailer" >"$D/lookalike.sql"
# A dollar tag that opens at column 1: BSD awk's substr(s, 0, 1) is the first character, not "".
printf 'CREATE FUNCTION f() RETURNS void LANGUAGE sql AS\n$$\nCOMMIT;\n$$;\n%s' "$trailer" >"$D/lookalike-col1.sql"
touch -d 2026-12-01T03:00:00 "$D"/*.sql
GOOD=$D/almanac-2026-12-01.sql
LOST=2026-12-09T08:00:00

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

# run_restore args...: rc, stdout and stderr land in $rc, $TMP/out, $TMP/err.
cwd=$TMP
run_restore() {
  : >"$LOG"
  [ -n "${KEEP_PINS:-}" ] || rm -f "$STATE"/backups/pinned-*
  rm -f "$STATE"/backups/before-restore-* "$TMP"/go-state/backups/before-restore-*
  rc=0
  (cd "$cwd" && "$here/restore" "$@") >"$TMP/out" 2>"$TMP/err" || rc=$?
}
called() { grep -c -- "$1" "$LOG" || true; }
said() { grep -c -- "$1" "$TMP/$2" || true; }
calls() { wc -l <"$LOG" | tr -d ' '; }
lost() { run_restore lost-volume --lost-at "$LOST" "$@"; }
# fixture NAME: a copy of tests/fixtures/restore/NAME.sql, dated before the loss.
fixture() {
  cp "$here/../tests/fixtures/restore/$1.sql" "$D/$1.sql"
  touch -d 2026-12-01T03:00:00 "$D/$1.sql"
  echo "$D/$1.sql"
}

# Arguments: refused with exit 2 before any docker call.
run_restore
check "no case: usage, no docker" "2 0" "$rc $(calls)"
run_restore lost-volume "$GOOD"
check "lost-volume without --lost-at: refused, no docker" "2 0" "$rc $(calls)"
run_restore lost-volume --lost-at yesterday "$GOOD"
check "lost-volume with an unparsed --lost-at: refused, no docker" "2 0" "$rc $(calls)"
run_restore lost-volume --lost-at 2026-02-30T00:00:00 "$GOOD"
check "lost-volume with an impossible --lost-at: refused, no docker" "2 0" "$rc $(calls)"
run_restore bad-migration --want-migration 5 "$GOOD"
check "bad-migration without --rollback: refused, no docker" "2 0" "$rc $(calls)"
run_restore bad-migration --rollback abc1234 "$GOOD"
check "bad-migration without --want-migration: refused, no docker" "2 0" "$rc $(calls)"
run_restore bad-migration --want-migration 5 --rollback prod "$GOOD"
check "bad-migration --rollback prod: refused" "2 0" "$rc $(calls)"

# dump-missing-or-empty: refused before anything is stopped or dropped.
lost "$D/almanac-2026-11-99.sql"
check "missing dump: refused before docker" "1 0 1" "$rc $(calls) $(said 'missing or empty' err)"
lost "$D/empty.sql"
check "empty dump: refused before docker" "1 0 1" "$rc $(calls) $(said 'missing or empty' err)"

# dump-truncated: no trailer, refused before docker.
lost "$D/cut.sql"
check "truncated dump: refused before docker" "1 0 1" "$rc $(calls) $(said 'cut short' err)"

# own-transaction: a dump with its own COMMIT is refused before docker; lookalikes are not.
lost "$D/txn.sql"
check "dump with its own COMMIT: refused before docker" "1 0 1" "$rc $(calls) $(said 'its own transaction' err)"
lost "$D/lookalike.sql"
check "COPY rows and a function body that start with COMMIT or BEGIN: restores" "0" "$rc"
lost "$D/lookalike-col1.sql"
check "a dollar body opened at column 1 holding a COMMIT line: restores" "0" "$rc"
# Real pg_dump 17.11 output (tests/fixtures/restore). Only the large-object dump ends its own
# transaction: pg_dump wraps large objects in BEGIN; and COMMIT;.
for fx in comment-line-starts-commit comment-line-is-commit nested-dollar-quotes begin-atomic plpgsql-function dollar-in-identifier; do
  lost "$(fixture $fx)"
  check "pg_dump $fx: restores" "0" "$rc"
done
lost "$(fixture large-object)"
check "pg_dump large-object: refused before docker" "1 0 1" "$rc $(calls) $(said 'its own transaction' err)"

# pin-clobber: an existing pin with other bytes is refused before docker and left as it was.
printf 'the only good copy\n' >"$STATE/backups/pinned-almanac-2026-12-01.sql"
cp -p "$STATE/backups/pinned-almanac-2026-12-01.sql" "$TMP/pin-before"
KEEP_PINS=1 lost "$GOOD"
check "existing pin with other bytes: refused before docker, names both files" "1 0 1 1" \
  "$rc $(calls) $(said "$STATE/backups/pinned-almanac-2026-12-01.sql" err) $(said "$GOOD" err)"
check "existing pin with other bytes: pin unchanged" "0" "$(cmp -s "$TMP/pin-before" "$STATE/backups/pinned-almanac-2026-12-01.sql"; echo $?)"
cp -p "$GOOD" "$STATE/backups/pinned-almanac-2026-12-01.sql"
inode() { stat -c %i "$1" 2>/dev/null || stat -f %i "$1"; }
pin_inode=$(inode "$STATE/backups/pinned-almanac-2026-12-01.sql")
KEEP_PINS=1 lost "$GOOD"
check "existing pin with the same bytes: restores" "0" "$rc"
check "existing pin with the same bytes: not copied again" "$pin_inode" \
  "$(inode "$STATE/backups/pinned-almanac-2026-12-01.sql")"

# lost-at: a dump written at or after the loss is refused before docker.
run_restore lost-volume --lost-at 2026-12-01T02:00:00 "$GOOD"
check "dump newer than the loss: refused before docker" "1 0 1" "$rc $(calls) $(said 'not before the loss' err)"

# The good path.
lost "$GOOD"
check "lost-volume good: exits 0" "0" "$rc"
order=$(sed -n -e 's/.* stop almanac backup .*/stop/p' -e 's/.* ps -q --status running db .*/ps/p' -e 's/.* dropdb .*/drop/p' \
  -e 's/.* pg_dump .*/save/p' -e 's/.* createdb .*/create/p' -e 's/.* -q -1 .*/load/p' -e 's/.*setval.*/setval/p' -e 's/.*count(\*) from runs.*/facts/p' "$LOG" | tr '\n' ' ')
check "lost-volume good: stop, ps, save, drop, create, load, setval, facts" "stop ps save drop create load setval facts " "$order"
check "lost-volume good: every call goes to compose.prod.yaml" "$(calls)" "$(called '^docker compose -f compose.prod.yaml -p brined-almanac-prod ')"
check "lost-volume good: psql runs with ON_ERROR_STOP" "3" "$(called 'psql -U almanac -d almanac -v ON_ERROR_STOP=1 ')"
check "lost-volume good: pinned copy matches the dump" "0" "$(cmp -s "$GOOD" "$STATE/backups/pinned-almanac-2026-12-01.sql"; echo $?)"
check "lost-volume good: psql's result tables are not shown" "0" "$(said RESULT-TABLE out)"
check "lost-volume good: says ok and prints mise run deploy as the next command" "1 1 1" \
  "$(said '^restore: ok' out) $(said '^  mise run deploy$' out) $(said 'mise run deploy -- --allow-pending' out)"
check "lost-volume good: the ok line names the prod compose file and project" "1 0" \
  "$(said '^restore: ok, .* compose.prod.yaml, project brined-almanac-prod' out) $(said 'not the prod stack' err)"
check "lost-volume good: prints an orphan query per tracker" "1 1 1" \
  "$(said 'almanac:KEY' out) $(said "'almanac-key:'||left(encode(sha256(convert_to(key,'UTF8')),'hex'),16)" out) $(said 'almanac_key.any: entry.after:2026-12-01' out)"

# saved: what the store held is dumped before dropdb, and a dump that is not whole stops the restore.
saved() { find "$STATE/backups" -name 'before-restore-*.sql'; }
check "saved: the store before is kept, outside backup's prune, and named" "1 THE STORE BEFORE 1" \
  "$(saved | wc -l | tr -d ' ') $(cat "$(saved)" /dev/null | head -n 1) $(said "^restore: saved the store as it is now to $(saved)$" out)"
check "saved: from the stack's own database" "1" "$(called 'exec -T db pg_dump -U almanac almanac $')"
for fail in DUMP_FAIL DUMP_CUT LOOKUP_FAIL; do
  export "$fail=1"
  lost "$GOOD"
  check "saved, $fail: refused, nothing dropped, and no half file kept" "1 0 0 1" \
    "$rc $(called dropdb) $(find "$STATE/backups" -name '*before-restore*' | wc -l | tr -d ' ') $(said 'nothing was dropped' err)"
  unset "$fail"
done
export DUMP_FAIL=1
lost "$GOOD"
check "saved: a store that cannot be dumped: says how to go on without it" "1" \
  "$(said 'docker exec brined-almanac-prod-db-1 dropdb -U almanac almanac, and run this again' err)"
unset DUMP_FAIL
export NO_DB=1
lost "$GOOD"
check "saved: no database yet: nothing to save, and it restores" "0 0 0 1" \
  "$rc $(called pg_dump) $(saved | wc -l | tr -d ' ') $(said 'no database almanac yet' out)"
export PSQL_FAIL=1
lost "$GOOD"
check "saved: no database yet, and the load fails: offers no saved store" "1 0" "$rc $(said 'before-restore-' err)"
unset NO_DB
lost "$GOOD"
check "saved, the load fails: prints how to load it" "1 1 1 1" "$rc \
$(said '^  docker exec brined-almanac-prod-db-1 dropdb -U almanac --if-exists almanac$' err) \
$(said '^  docker exec brined-almanac-prod-db-1 createdb -U almanac almanac$' err) \
$(said "^  docker exec -i brined-almanac-prod-db-1 psql -U almanac -d almanac -v ON_ERROR_STOP=1 -q -1 <$(saved) >/dev/null\$" err)"
check "saved, the load fails: a retry's file is not the store from before the first try" "1" "$(said 'If an earlier try failed too, use its file' err)"
unset PSQL_FAIL
export RUNS=0
lost "$GOOD"
check "saved, a STOP: prints how to load it" "1 1" "$rc $(said '^  docker exec -i brined-almanac-prod-db-1 psql ' err)"
unset RUNS

# stop-first: a failed stop leaves the store alone.
export STOP_FAIL=1
lost "$GOOD"
check "stop fails: refused, nothing dropped" "1 0" "$rc $(called dropdb)"
unset STOP_FAIL

# db-gone: almanac and backup are stopped, nothing is dropped, and it names deploy --db-only.
export DB_ID=''
lost "$GOOD"
check "db not running: refused after the stop, nothing dropped" "1 1 0" "$rc $(called 'stop almanac backup') $(called dropdb)"
check "db not running: names mise run deploy -- --db-only" "1" "$(said 'mise run deploy -- --db-only' err)"
unset DB_ID

# psql-error: non-zero exit, psql's stderr kept, no setval, no success.
export PSQL_FAIL=1
lost "$GOOD"
check "psql fails: exit 1, no setval, no ok" "1 0 0" "$rc $(called setval) $(said '^restore: ok' out)"
check "psql fails: psql's error reaches stderr" "1" "$(said 'relation already exists' err)"
check "psql fails: says partial or empty, names the pin to retry with" "1 1" \
  "$(said 'partial or empty' err) $(said "again with $STATE/backups/pinned-almanac-2026-12-01.sql" err)"
unset PSQL_FAIL

# retry: a failed attempt after a good one reports no success from the earlier one.
lost "$GOOD"
check "retry: first attempt ok" "0" "$rc"
export PSQL_FAIL=1
lost "$GOOD"
check "retry: failed second attempt exits 1, no ok" "1 0" "$rc $(said '^restore: ok' out)"
unset PSQL_FAIL

# setval-not-applied: a store whose run_seq stays at the dump's value is a STOP.
export SETVAL_FAIL=1
lost "$GOOD"
check "setval fails: exit 1, no ok, names the pin" "1 0 1" "$rc $(said '^restore: ok' out) $(said "$STATE/backups/pinned-almanac-2026-12-01.sql" err)"
unset SETVAL_FAIL
export SETVAL_NOOP=1
lost "$GOOD"
check "setval did not take: STOP" "1 1 0" "$rc $(said 'STOP: run_seq' err) $(said '^restore: ok' out)"
unset SETVAL_NOOP
check "setval is idempotent: greatest of the old value and now" "1" \
  "$(lost "$GOOD"; called "setval('run_seq', greatest((select last_value from run_seq), extract(epoch from now())::bigint))")"

# empty-restore: no runs is a STOP.
export RUNS=0
lost "$GOOD"
check "no runs: STOP, names the pin" "1 1 1" "$rc $(said 'STOP: the restored store holds no runs' err) $(said "$STATE/backups/pinned-almanac-2026-12-01.sql" err)"
unset RUNS

# lost-volume: a store whose first run started after the loss is a STOP.
FIRST=$(($(date +%s) + 60))
export FIRST
lost "$GOOD"
check "first run after the loss: STOP" "1 1" "$rc $(said 'STOP: the store.s first run started after the loss' err)"
unset FIRST

# bad-migration: a store past --want-migration is a STOP.
export MIG=6
run_restore bad-migration --want-migration 5 --rollback abc1234 "$GOOD"
check "migration past want: STOP" "1 1 0" "$rc $(said 'STOP: the store is at migration 6, past 5' err) $(said '^restore: ok' out)"
export MIG=5
run_restore bad-migration --want-migration 5 --rollback abc1234 "$GOOD"
check "migration at want: ok, prints the rollback" "0 1" "$rc $(said '^  mise run deploy -- --rollback abc1234 --allow-pending$' out)"
unset MIG

# A pinned dump is used as is, not pinned again.
cp -p "$GOOD" "$D/pinned-almanac-2026-12-01.sql"
lost "$D/pinned-almanac-2026-12-01.sql"
check "pinned dump: restores, no second pin" "0 0" "$rc $(find "$STATE/backups" -name 'pinned-pinned-*' | wc -l | tr -d ' ')"

# A relative dump path resolves from the caller's directory.
cwd=$D
lost almanac-2026-12-01.sql
check "relative dump path: restores from the caller's directory" "0" "$rc"
cwd=$TMP

# BRINED_ALMANAC_COMPOSE_FILE and _PROJECT point every call elsewhere.
export BRINED_ALMANAC_COMPOSE_FILE=other.yaml BRINED_ALMANAC_COMPOSE_PROJECT=proj
lost "$GOOD"
check "compose overrides: every call goes to them" "0 $(calls)" "$rc $(called '^docker compose -f other.yaml -p proj ')"
check "compose overrides: the ok line names them and warns it is not prod" "1 1" \
  "$(said '^restore: ok, .* other.yaml, project proj' out) $(said 'not the prod stack' err)"
unset BRINED_ALMANAC_COMPOSE_FILE BRINED_ALMANAC_COMPOSE_PROJECT

# override NAME SAYS [VAR=VALUE | VAR]...: a whole override changed by these, which is refused before
# docker for both stacks.
override() {
  local name=$1 says=$2 stack change
  shift 2
  for stack in rust go; do
    export BRINED_ALMANAC_COMPOSE_FILE=other.yaml BRINED_ALMANAC_COMPOSE_PROJECT=proj
    for change; do
      case $change in
        *=*) export "${change?}" ;;
        *) unset "$change" ;;
      esac
    done
    if [ "$stack" = go ]; then lost --go "$D/go.sql"; else lost "$D/rust.sql"; fi
    check "$stack override refused: $name" "1 0 1" "$rc $(calls) $(said "$says" err)"
    unset BRINED_ALMANAC_COMPOSE_FILE BRINED_ALMANAC_COMPOSE_PROJECT
  done
}

# The other implementation's dump is refused before docker, both ways round. Each marks its store
# with its migrator's own table.
printf 'CREATE TABLE public._sqlx_migrations (\n    version bigint\n);\n%s' "$trailer" >"$D/rust.sql"
printf 'CREATE TABLE public.store_schema_version (\n    id integer\n);\n%s' "$trailer" >"$D/go.sql"
# A row that only mentions the other side's table is data.
printf 'CREATE TABLE public.store_schema_version (\n    id integer\n);\nCOPY public.t (a) FROM stdin;\nCREATE TABLE public._sqlx_migrations (\n\\.\n%s' "$trailer" >"$D/go-mentions.sql"
touch -d 2026-12-01T03:00:00 "$D"/{rust,go,go-mentions}.sql
export BRINED_ALMANAC_GO_STATE=$TMP/go-state
mkdir -p "$BRINED_ALMANAC_GO_STATE/backups"
override "Rust prod's project" "is prod's project" BRINED_ALMANAC_COMPOSE_PROJECT=brined-almanac-prod
override "Go prod's project" "is prod's project" BRINED_ALMANAC_COMPOSE_PROJECT=brined-almanac-go-prod
override "Rust prod's file" "is compose.prod.yaml" BRINED_ALMANAC_COMPOSE_FILE=compose.prod.yaml
override "Go prod's file" "is compose.go.prod.yaml" BRINED_ALMANAC_COMPOSE_FILE=./compose.go.prod.yaml
ln -s "$here/../compose.prod.yaml" "$TMP/link.yaml"
override "a symlink to Rust prod's file" "is compose.prod.yaml" "BRINED_ALMANAC_COMPOSE_FILE=$TMP/link.yaml"
override "a file and no project" "set both" BRINED_ALMANAC_COMPOSE_PROJECT
override "a project and no file" "set both" BRINED_ALMANAC_COMPOSE_FILE
override "an empty project" "set both" BRINED_ALMANAC_COMPOSE_PROJECT=
override "both empty" "set both" BRINED_ALMANAC_COMPOSE_PROJECT= BRINED_ALMANAC_COMPOSE_FILE=
unset BRINED_ALMANAC_GO_STATE

lost "$D/rust.sql"
check "a Rust dump into the Rust stack: restores" "0" "$rc"
lost "$D/go.sql"
check "a Go dump into the Rust stack: refused before docker, says which stack" "1 0 1" "$rc $(calls) $(said "is the Go stack's" err)"
run_restore bad-migration --want-migration 5 --rollback abc1234 "$D/go.sql"
check "a Go dump into the Rust stack, bad-migration: refused before docker" "1 0" "$rc $(calls)"

# after-switch: once scripts/switch made a stack the live one, only a dump that carries that switch's
# mark is good. Every older one lacks what the other stack filed.
export BRINED_ALMANAC_GO_STATE=$TMP/go-state
mkdir -p "$BRINED_ALMANAC_GO_STATE/backups"
marked() { sed "2a\\
\\
COMMENT ON TABLE public.runs IS 'scripts/switch $2';
" "$D/$1.sql"; }
for s in rust go; do
  marked $s 20261201t000000z >"$D/$s-now.sql"
  marked $s 20261101t000000z >"$D/$s-earlier.sql"
  # A row that only quotes the mark is data.
  { cat "$D/$s.sql"; printf "COPY public.t (a) FROM stdin;\nCOMMENT ON TABLE public.runs IS 'scripts/switch 20261201t000000z';\n\\\\.\n%s" "$trailer"; } >"$D/$s-quotes.sql"
done
touch -d 2026-12-01T03:00:00 "$D"/{rust,go}-{now,earlier,quotes}.sql
# after STACK LIVE-STACK DUMP WANT...
after() {
  local stack=$1 line=$2 dump=$3 flag=
  [ "$stack" = rust ] || flag=--go
  echo "$line" >"$STATE/live-stack"
  # shellcheck disable=SC2086
  lost $flag "$D/$dump.sql"
}
now=20261201t000000z before=20261101t000000z
for s in rust go; do
  other=go dir=$STATE
  if [ $s = go ]; then other=rust dir=$BRINED_ALMANAC_GO_STATE; fi
  cp "$D/$s-now.sql" "$dir/backups/almanac-switch-$now.sql"
  for old in $s $s-earlier $s-quotes; do
    after $s "$s $now" "$old"
    check "$s is live since a switch, dump [$old]: refused before docker, and names the one to use" "1 0 1 1" \
      "$rc $(calls) $(said 'is from before the switch' err) $(said "^restore:   $dir/backups/almanac-switch-$now.sql\$" err)"
  done
  after $s "$s $now" "$s-now"
  check "$s is live since a switch, a dump from after it: restores" "0" "$rc"
  after $s "switching-to-$other $now $before" "$s-earlier"
  check "$s is still the live store mid-switch: a dump since it became that restores" "0" "$rc"
  after $s "switching-to-$other $now $before" $s
  check "$s is still the live store mid-switch: one from before that is refused" "1 0" "$rc $(calls)"
  for line in "$other $now" "switching-to-$s $now" "switching-to-$other $now" $s; do
    after $s "$line" $s
    check "$s, live-stack [$line]: any dump of it restores" "0" "$rc"
  done
  rm "$dir/backups/almanac-switch-$now.sql"
done
# A throwaway that names only its own state dir does not look at the Rust stack's default one.
echo "go $now" >"$RUST_DEFAULT/live-stack"
export BRINED_ALMANAC_COMPOSE_FILE=other.yaml BRINED_ALMANAC_COMPOSE_PROJECT=proj
unset BRINED_ALMANAC_STATE
lost --go "$D/go.sql"
check "a throwaway's restore ignores prod's live-stack" "0" "$rc"
unset BRINED_ALMANAC_COMPOSE_FILE BRINED_ALMANAC_COMPOSE_PROJECT BRINED_ALMANAC_GO_STATE
export BRINED_ALMANAC_STATE=$STATE
rm "$RUST_DEFAULT/live-stack" "$STATE/live-stack"
rm -f "$TMP"/go-state/backups/*

# The Go stack: its own compose file, database and state dir.
export BRINED_ALMANAC_GO_STATE=$TMP/go-state
mkdir -p "$BRINED_ALMANAC_GO_STATE/backups"
rust_pins=$(find "$STATE/backups" | sort)
export KEEP_PINS=1
lost --go "$D/rust.sql"
check "go: a Rust dump: refused before docker, says which stack" "1 0 1" "$rc $(calls) $(said "is the Rust stack's" err)"
lost --go "$GOOD"
check "go: a dump with neither table: refused before docker" "1 0 1" "$rc $(calls) $(said 'no store_schema_version table' err)"
run_restore bad-migration --go --want-migration 2 --rollback abc1234 "$D/rust.sql"
check "go: a Rust dump, bad-migration: refused before docker" "1 0" "$rc $(calls)"
lost --go "$D/go-mentions.sql"
check "go: a COPY row that names Rust's table: restores" "0" "$rc"
lost --go "$D/go.sql"
check "go lost-volume: ok, and every call goes to compose.go.prod.yaml" "0 $(calls)" "$rc $(called '^docker compose -f compose.go.prod.yaml -p brined-almanac-go-prod ')"
check "go lost-volume: psql, dropdb and createdb use its own role and database" "3 1 1" \
  "$(called 'psql -U brined_almanac_go -d brined_almanac_go -v ON_ERROR_STOP=1 ') $(called 'dropdb -U brined_almanac_go --if-exists brined_almanac_go ') $(called 'createdb -U brined_almanac_go brined_almanac_go ')"
check "go lost-volume: reads goose's version, never sqlx's" "1 0" "$(called 'from store_schema_version') $(called '_sqlx_migrations')"
check "go lost-volume: pins in its own state dir, and leaves Rust's alone" "yes $rust_pins" \
  "$([ -e "$BRINED_ALMANAC_GO_STATE/backups/pinned-go.sql" ] && echo yes) $(find "$STATE/backups" | sort)"
check "go lost-volume: prints the Go deploy, and names the project" "1 1 1" \
  "$(said '^  mise run deploy -- --go$' out) $(said 'mise run deploy -- --go --allow-pending' out) $(said '^restore: ok, .* compose.go.prod.yaml, project brined-almanac-go-prod' out)"
export DB_ID=''
lost --go "$D/go.sql"
check "go, db not running: names the Go --db-only deploy" "1 1" "$rc $(said 'mise run deploy -- --go --db-only' err)"
unset DB_ID
export MIG=3
run_restore bad-migration --go --want-migration 2 --rollback abc1234 "$D/go.sql"
check "go, migration past want: STOP" "1 1" "$rc $(said 'STOP: the store is at migration 3, past 2' err)"
export MIG=2
run_restore bad-migration --go --want-migration 2 --rollback abc1234 "$D/go.sql"
check "go, migration at want: ok, prints the Go rollback" "0 1" "$rc $(said '^  mise run deploy -- --go --rollback abc1234 --allow-pending$' out)"
unset MIG KEEP_PINS
export PSQL_FAIL=1
lost --go "$D/go.sql"
check "go, the load fails: names its own container, role and saved store" "1 1" \
  "$rc $(said "^  docker exec -i brined-almanac-go-prod-db-1 psql -U brined_almanac_go -d brined_almanac_go .*<$BRINED_ALMANAC_GO_STATE/backups/before-restore-" err)"
unset PSQL_FAIL

# A Go restore pins and saves in its state dir, so that may not be Rust's, by any name.
go_dir_refused() {
  lost --go "$D/go.sql"
  check "go state dir refused: $1" "1 0 1" "$rc $(calls) $(said 'the Go stack needs its own' err)"
}
GO_STATE=$BRINED_ALMANAC_GO_STATE
export BRINED_ALMANAC_GO_STATE=$STATE
go_dir_refused "Rust's"
export BRINED_ALMANAC_GO_STATE=$RUST_DEFAULT
go_dir_refused "Rust's default, with BRINED_ALMANAC_STATE set elsewhere"
ln -s "$STATE" "$TMP/link-to-rust"
export BRINED_ALMANAC_GO_STATE=$TMP/link-to-rust
go_dir_refused "a symlink to Rust's"
export BRINED_ALMANAC_GO_STATE=$GO_STATE
mv "$GO_STATE/backups" "$GO_STATE/backups.own"
ln -s "$STATE/backups" "$GO_STATE/backups"
go_dir_refused "its backups dir is a symlink to Rust's"
rm "$GO_STATE/backups"
mv "$GO_STATE/backups.own" "$GO_STATE/backups"
# A throwaway has one state dir, under both names, and it is not Rust's default.
export BRINED_ALMANAC_COMPOSE_FILE=other.yaml BRINED_ALMANAC_COMPOSE_PROJECT=proj BRINED_ALMANAC_STATE=$GO_STATE
lost --go "$D/go.sql"
check "go throwaway: one state dir under both names restores" "0" "$rc"
export BRINED_ALMANAC_GO_STATE=$RUST_DEFAULT
go_dir_refused "Rust's default, from a throwaway"
unset BRINED_ALMANAC_COMPOSE_FILE BRINED_ALMANAC_COMPOSE_PROJECT
export BRINED_ALMANAC_STATE=$STATE BRINED_ALMANAC_GO_STATE=$GO_STATE

# never-starts: across every case above, nothing reached up, start, restart or run.
check "no case starts a container" "0" "$(grep -cE ' (up|start|restart|run) ' "$ALL" || true)"

[ "$fails" -eq 0 ] || exit 1
