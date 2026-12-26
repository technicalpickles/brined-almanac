#!/usr/bin/env bash
# Tests for scripts/switch: what it refuses, that a dry run changes nothing, the order of the steps,
# and where a rerun picks up. A fake docker plays both stacks from files, and a fake deploy records
# its arguments, so nothing here reads or runs SQL; scripts/switch-rehearsal does that on real stores.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
REPO=$TMP/repo
W=$TMP/world # the fake stacks: <side>.almanac, <side>.env, <side>.unfinished, <side>.missing
LOG=$TMP/log
export W LOG
mkdir -p "$REPO/scripts" "$TMP/bin" "$TMP/home"
cp "$here/switch" "$here/stacks.sh" "$REPO/scripts/"

cat >"$REPO/scripts/deploy" <<'STUB'
#!/usr/bin/env bash
echo "deploy $* [live-stack=$(cut -d ' ' -f 1 "$BRINED_ALMANAC_STATE/live-stack")] [project=${BRINED_ALMANAC_COMPOSE_PROJECT:-}]" >>"$LOG"
side=rust
[ "${1:-}" != --go ] || side=go
[ ! -e "$W/deploy-fails" ] || { echo restarting >"$W/$side.almanac"; exit 1; }
[ "$(readlink "$BRINED_ALMANAC_STATE/switch.lock")" = "$BRINED_ALMANAC_SWITCH_LOCK" ] || { echo "the deploy cannot tell the lock is its caller's" >&2; exit 1; }
echo running >"$W/$side.almanac"
STUB

cat >"$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >>"$LOG"
[ ! -e "$W/docker-fails" ] || exit 1
# $W/fail-at is the number of the one call that fails.
echo >>"$W/calls"
if [ -e "$W/fail-at" ] && [ "$(wc -l <"$W/calls" | tr -d ' ')" -eq "$(cat "$W/fail-at")" ]; then
  echo "$*" >"$W/failed"
  exit 1
fi
side=rust
case "$*" in *go-prod* | *"go123"* | *t-go* | *brined-almanac-go:*) side=go ;; esac
image=brined-almanac:abc1234
[ "$side" = rust ] || image=brined-almanac-go:def5678
other() { [ "$side" = rust ] && echo go || echo rust; }
state=$(cat "$W/$side.almanac")
case "$*" in
  "ps -a --filter "*) [ "$state" = none ] || cat "$W/$side.image" 2>/dev/null || echo "$image" ;;
  "ps -a --no-trunc "*) [ "$state" = none ] || echo "$state $(cat "$W/$side.image" 2>/dev/null || echo "$image") ${side}123" ;;
  "ps -q "*" --filter health=healthy") [ "$state" != running ] || echo "${side}123" ;;
  "ps -q -a "*) [ "$state" = none ] || echo "${side}123" ;;
  "ps -q "*) case $state in running | restarting) echo "${side}123" ;; esac ;;
  "rm ${side}123") case $state in running | restarting) exit 1 ;; none) exit 1 ;; *) echo none >"$W/$side.almanac" ;; esac ;;
  "inspect --format "*"NetworkSettings"*) echo "net " ;;
  "inspect --format "*) ! grep -q READ_ONLY=0 "$W/$side.env" || echo xx ;;
  "image inspect "*) [ ! -e "$W/$side.noimage" ] ;;
  "volume inspect "*) [ ! -e "$W/$side.novolume" ] ;;
  "run "*sha256sum*) case "$*" in *"cd /go;"*) f=go ;; *) f=rust ;; esac; cat "$W/$f.files" ;;
  "run "*" cp -a "*) case "$*" in *"/go/\$f ] || cp"*) cp "$W/go.files" "$W/rust.files" ;; *) cp "$W/rust.files" "$W/go.files" ;; esac
    [ ! -e "$W/torn-files" ] || echo torn >>"$W/go.files" ;;
  "run "*) echo tarball ;;
  *" config --format json almanac")
    jq -Rn '{services: {almanac: {environment: ([inputs | split("=") | {(.[0]): .[1]}] | add)}}}' <"$W/$side.env" ;;
  *" ps -q"*" db") echo db123 ;;
  *" stop -t 60 almanac"*)
    [ "$state" = none ] || echo exited >"$W/$side.almanac"
    # Work that came in between the last count and the stop.
    [ ! -e "$W/$side.late" ] || mv "$W/$side.late" "$W/$side.unfinished" ;;
  *" start almanac") [ "$state" != none ] || exit 1; echo running >"$W/$side.almanac" ;;
  *" logs "*) echo "$side's log" ;;
  *" pg_dump "*)
    echo "-- $side"
    [ ! -e "$W/$side.loaded" ] || sed -n "s/^COMMENT ON TABLE runs/COMMENT ON TABLE public.runs/p" "$W/$side.loaded"
    echo "-- PostgreSQL database dump complete" ;;
  *"information_schema.columns"*) cat "$W/$side.schema" ;;
  *"FROM pending"*) cat "$W/$side.unfinished" ;;
  *"pg_stat_activity"*) cat "$W/$side.clients" 2>/dev/null || true ;;
  *"FROM pg_database"*) if [ -e "$W/go.kept" ]; then echo 1; else echo 0; fi ;;
  *" RENAME TO "*"_before_"*) touch "$W/go.kept" ;;
  *"GROUP BY 1 ORDER BY 1"*) echo 'failed|1' ;;
  *"' runs, '"*) echo "2 runs, 1 applied outbox rows and 3 seen rows; run_seq is at 7" ;;
  *"LEFT JOIN runs"*)
    printf 'failed\trun-3:0\n'
    case "$*" in *"AND r.failed"*) printf 'run failed\trun-4\n' ;; esac ;;
  *"SELECT last_value FROM run_seq")
    if [ -e "$W/$side.seq" ]; then cat "$W/$side.seq"; else echo 7; fi ;;
  *"COPY (SELECT"*)
    [ ! -e "$W/lose-rows" ] || [ ! -e "$W/$side.loaded" ] || exit 0
    printf 'almanac\tscan\trow-1\tthen\nalmanac\tscan\trow-2\tthen\n'
    # The side it was copied from has taken in one more.
    [ ! -e "$W/still-writes" ] || [ ! -e "$W/$(other).loaded" ] || printf 'almanac\tscan\trow-3\tthen\n' ;;
  *" psql "*" -c "*) ;;
  *" psql "*)
    cat >"$W/$side.loaded"
    [ -e "$W/seq-stays" ] || sed -n "s/^SELECT setval.* \([0-9]*\) + 1000, .*/\1/p" "$W/$side.loaded" | awk '{ print $1 + 1000 }' >"$W/$side.seq"
    # Something is started by hand during the copy.
    [ ! -e "$W/starts" ] || echo running >"$W/$(cat "$W/starts").almanac" ;;
esac
STUB
printf '#!/bin/sh\nexit 0\n' >"$TMP/bin/caffeinate"
# The real ln, except that $W/before-lock is a script that runs once before a lock is made.
cat >"$TMP/bin/ln" <<STUB
#!/usr/bin/env bash
if [ -e "\$W/before-lock" ]; then mv "\$W/before-lock" "\$W/ran"; . "\$W/ran"; fi
exec $(command -v ln) "\$@"
STUB
chmod +x "$TMP/bin/docker" "$TMP/bin/ln" "$TMP/bin/caffeinate" "$REPO/scripts/deploy"
export PATH="$TMP/bin:$PATH" HOME=$TMP/home
export BRINED_ALMANAC_STATE=$TMP/rust-state BRINED_ALMANAC_GO_STATE=$TMP/go-state BRINED_ALMANAC_SWITCH_DRAIN_SECONDS=0
RUST=$BRINED_ALMANAC_STATE

fails=0
check() {
  if [ "$2" = "$3" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1: want [$2] got [$3]"
    fails=$((fails + 1))
  fi
}

schema() { sed -n "s/^$1_schema='\(.*\)'\$/\1/p" "$here/switch"; }
# world LIVE: both stacks deployed, LIVE's almanac running, and the other as a cutover finds it.
world() {
  rm -rf "$W" "$RUST" "$BRINED_ALMANAC_GO_STATE"
  mkdir -p "$W" "$RUST" "$BRINED_ALMANAC_GO_STATE"
  for side in rust go; do
    printf 'SKIFT_ADDRESS=http://skift.invalid\nALMANAC_MODE=live\nALMANAC_READ_ONLY=0\n' >"$W/$side.env"
    echo exited >"$W/$side.almanac"
    echo '0 waiting, 0 running, 0 not delivered' >"$W/$side.unfinished"
    printf '%s-sum episodes/episodes.json\n' "$side" >"$W/$side.files"
    schema "$side" >"$W/$side.schema"
  done
  echo running >"$W/$1.almanac"
  # As a switch leaves it: the side that is not live has no container, and its build is noted.
  [ "$1" = rust ] || { echo go 20260101t000000z >"$RUST/live-stack"; echo none >"$W/rust.almanac"; echo brined-almanac:abc1234 >"$RUST/build-rust"; }
}
run_switch() {
  : >"$LOG"
  rc=0
  "$REPO/scripts/switch" "$@" >"$TMP/out" 2>"$TMP/err" || rc=$?
}
state_of() { if [ "$1" = rust ]; then echo "$RUST"; else echo "$BRINED_ALMANAC_GO_STATE"; fi; }
said() { grep -c -- "$1" "$TMP/out" "$TMP/err" | awk -F: '{ n += $2 } END { print n }'; }
called() { grep -c -- "$1" "$LOG" || true; }
marker() { if [ -e "$RUST/live-stack" ]; then cut -d ' ' -f 1 "$RUST/live-stack"; else echo none; fi; }
# Calls that change a stack, whatever the script says it did.
changed() { grep -cE '^deploy |^docker (compose .* (stop|start|up) |run .*(cp -a| check)|compose .*(CREATE|DROP|ALTER) DATABASE)' "$LOG" || true; }

for args in '' '--to' '--to python' '--to go --force'; do
  world rust
  # shellcheck disable=SC2086
  run_switch $args
  check "arguments [$args]: usage" "2 0" "$rc $(wc -l <"$LOG" | tr -d ' ')"
done

world rust
before=$(find "$RUST" "$BRINED_ALMANAC_GO_STATE" | sort)
run_switch --to go
check "dry run: exits 0, says what would cross and changes nothing" "0 0 1 1" "$rc $(changed) $(said '2 runs, 1 applied') $(said 'nothing was changed')"
check "dry run: writes no file" "$before" "$(find "$RUST" "$BRINED_ALMANAC_GO_STATE" | sort)"

# refused NAME WANT: a dry run and a real one both refuse, say WANT, and change nothing.
refused() {
  local name=$1 want=$2 to=$3 was
  was=$(marker)
  run_switch --to "$to"
  check "$name: the dry run refuses" "1 0 1" "$rc $(changed) $(said "$want")"
  run_switch --to "$to" --apply
  check "$name: so does --apply" "1 0 1 $was" "$rc $(changed) $(said "$want") $(marker)"
}
world rust; echo none >"$W/go.almanac"
refused "go was never deployed" "no almanac container, so there is no build" go
world rust; echo brined-almanac-go:prod >"$W/go.image"
refused "go's container names :prod, which moves" "tag of its own" go
world rust; touch "$W/go.noimage"
refused "go's image is gone" "there is no image" go
world rust; sed -i.bak /READ_ONLY/d "$W/go.env"
refused "go is still read-only" "ALMANAC_READ_ONLY=0" go
world rust; echo SKIFT_ADDRESS=http://elsewhere.invalid >>"$W/go.env"
refused "the sides file into different skifts" "SKIFT_ADDRESS is not the same" go
world rust; echo 'runs(id)' >"$W/rust.schema"
refused "a migration changed a table" "columns this script knows" go
world rust; : >"$W/rust.files"
refused "no episodes file to carry" "no episodes file" go
world rust; touch "$W/go.novolume"
refused "a volume is missing" "no episodes volume" go
world rust; echo running >"$W/go.almanac"
refused "go already runs live" "already running live beside" go
world go; echo running >"$W/rust.almanac"
refused "rust runs beside a live go" "Rust almanac is running" rust
world rust; echo golang >"$RUST/live-stack"
refused "a live-stack nobody wrote" "neither rust, go nor switching" go
world rust; rm -r "$BRINED_ALMANAC_GO_STATE"; ln -s "$RUST" "$BRINED_ALMANAC_GO_STATE"
refused "one state dir is a symlink to the other" "are the same or one is inside" go
world rust; touch "$W/docker-fails"
refused "docker is down" "docker did not answer" go

world rust
run_switch --to rust --apply
check "rust to rust: nothing to do" "0 0 1" "$rc $(changed) $(said 'nothing to do')"

for to in go rust; do
  from=rust deployed='--keep-puller --rollback abc1234'
  if [ $to = go ]; then deployed='--go --rollback def5678'; else from=go; fi
  world $from
  run_switch --to $to --apply
  check "to $to: exits 0, and live-stack says $to" "0 $to" "$rc $(marker)"
  id=$(cut -d ' ' -f 2 "$RUST/live-stack")
  check "to $to: the old almanac has no container left to start, its build is noted, and its log is kept" "none 1 1" \
    "$(cat "$W/$from.almanac") $(grep -c "^brined-almanac.*:" "$RUST/build-$from") $(cat "$(state_of $from)"/logs/*-before-switch-to-$to.log | grep -c "$from's log")"
  check "to $to: dumps the new live store after the switch, among its backups" \
    "1 1" "$(grep -c "^COMMENT ON TABLE public.runs IS 'scripts/switch $id';" "$(state_of $to)/backups/almanac-switch-$id.sql") $(find "$(state_of $to)/backups" -type f | wc -l | tr -d ' ')"
  check "to $to: steps in order" "begin drain stop backup export load files verify commit start" \
    "$(sed -n 's/^switch: step \([a-z]*\):.*/\1/p' "$TMP/out" | xargs)"
  check "to $to: deploys the build it had, once live-stack says $to" "deploy $deployed [live-stack=$to] [project=]" "$(grep '^deploy ' "$LOG")"
  check "to $to: both sides dumped" "2 2" "$(find "$RUST/switches" -name '*.sql' | wc -l | tr -d ' ') $(find "$RUST/switches" -name '*.tar' | wc -l | tr -d ' ')"
  check "to $to: nobody else can read the dumps" "" "$(find "$RUST/switches" -type f -perm +077)"
  check "to $to: only $to's store is loaded" "no yes" "$([ -e "$W/$from.loaded" ] && echo yes || echo no) $([ -e "$W/$to.loaded" ] && echo yes || echo no)"
  check "to $to: no lock is left" "" "$(find "$RUST" -name '*lock*')"
  # Only Go records that a run failed, and only Go would have tried it again.
  lost=1
  [ $from = rust ] || lost=2
  check "to $to: says what was never filed" "1 $lost" "$(said "^switch: $lost finding(s) that $from failed to file") $(cat "$RUST"/switches/*/left-behind.tsv | wc -l | tr -d ' ')"
  run_switch --to $to --apply
  check "to $to, again: nothing to do" "0 0" "$rc $(changed)"
done

world rust; echo '0 waiting, 0 running, 2 not delivered' >"$W/rust.unfinished"
run_switch --to go --apply
check "work that does not drain: rust stays live and running, and nothing is copied" "1 rust running 0" \
  "$rc $(marker) $(cat "$W/rust.almanac") $(called ' cp -a ')"
echo exited >"$W/rust.almanac"
run_switch --to go --apply
check "unfinished work on a stopped rust: refused, and nothing is started" "1 rust exited" "$rc $(marker) $(cat "$W/rust.almanac")"

world rust; echo 'almanac by psql' >"$W/rust.clients"
run_switch --to go --apply
check "someone is connected to a store: stops before copying" "1 switching-to-go 0 1" "$rc $(marker) $(called ' pg_dump -U') $(said 'almanac by psql')"
run_switch --to rust --apply
check "asking for the live side again cancels, and starts it" "0 rust running" "$rc $(marker) $(cat "$W/rust.almanac")"
run_switch --to go --apply
check "every compose call pins its project" "0" "$(grep '^docker compose ' "$LOG" | grep -vcE ' -f compose\.(go\.)?prod\.yaml -p brined-almanac-(go-)?prod ' || true)"
run_switch --to rust --apply
check "a cancel copies nothing" "0 0" "$(called ' cp -a ') $(called '^deploy')"

world rust; touch "$W/lose-rows"
run_switch --to go --apply
check "rows missing afterwards: never becomes live" "1 switching-to-go 0 1" "$rc $(marker) $(called '^deploy') $(said "2 runs row(s) of rust's are missing")"

for wrong in "torn-files|cursor differs between the sides" "still-writes|runs changed while it was copied" "seq-stays|run_seq is at 7, not 1000 past"; do
  world rust; touch "$W/${wrong%%|*}"
  run_switch --to go --apply
  check "${wrong%%|*}: never becomes live" "1 switching-to-go 0 1" "$rc $(marker) $(called '^deploy') $(said "${wrong#*|}")"
done

# Go was started by hand, live, while a switch to it had stopped partway.
world rust; echo 'almanac by psql' >"$W/rust.clients"
run_switch --to go --apply
check "the new side's backup is stopped too, since it dumps as it likes" 1 "$(called 'go-prod stop -t 60 almanac backup')"
echo running >"$W/go.almanac"
run_switch --to rust --apply
check "a cancel stops the side it does not start" "0 rust running exited" "$rc $(marker) $(cat "$W/rust.almanac") $(cat "$W/go.almanac")"

# The switch before, which restore asks for, is named until a new one commits.
world go; echo 'almanac by psql' >"$W/rust.clients"
run_switch --to rust --apply
check "mid-switch: live-stack still names the one before" 1 "$(grep -cE '^switching-to-rust [0-9]{8}t[0-9]{6}z 20260101t000000z$' "$RUST/live-stack")"
run_switch --to go --apply
check "a cancel: live-stack names the one before" "0 go 20260101t000000z" "$rc $(cat "$RUST/live-stack")"
world go; echo '0 waiting, 0 running, 2 not delivered' >"$W/go.unfinished"
run_switch --to rust --apply
check "work that does not drain: live-stack names the one before" "1 go 20260101t000000z" "$rc $(cat "$RUST/live-stack")"
echo exited >"$W/go.almanac"
run_switch --to rust --apply
check "unfinished work on a stopped go: live-stack names the one before" "1 go 20260101t000000z" "$rc $(cat "$RUST/live-stack")"

world rust; touch "$W/deploy-fails"
run_switch --to go --apply
check "deploy fails: go is the live side, and it says nothing files" "1 go 1" "$rc $(marker) $(said 'so nothing files')"
run_switch --to go --apply
check "run again while it still crashes and restarts: tries again, and does not call that running" "1 1 0" "$rc $(called '^deploy ') $(said 'nothing to do')"
rm "$W/deploy-fails"
run_switch --to go --apply
check "run again: only stops and starts it, and copies nothing over what it holds" "0 start 0 1" \
  "$rc $(sed -n 's/^switch: step \([a-z]*\):.*/\1/p' "$TMP/out" | xargs) $(called ' cp -a ') $(called ' stop -t 60 almanac')"

# A deploy that fails before it makes a container leaves neither side with one.
world go; touch "$W/deploy-fails"
run_switch --to rust --apply
echo none >"$W/rust.almanac"; rm "$W/deploy-fails"
run_switch --to go --apply
check "back to go after rust would not start: goes, on the build noted for it" "0 go 1" "$rc $(marker) $(called '^deploy --go --rollback def5678')"

# Rust live, with a read-only Go one beside it, as before any switch.
world rust; sed -i.bak '/READ_ONLY/d' "$W/go.env"; echo running >"$W/go.almanac"
run_switch --to rust --apply
check "rust to rust beside a read-only go: nothing to do" "0 0 1" "$rc $(changed) $(said 'nothing to do')"
echo exited >"$W/rust.almanac"
run_switch --to rust --apply
check "rust is down beside a read-only go: starts it, and leaves go alone" "0 running running" "$rc $(cat "$W/rust.almanac") $(cat "$W/go.almanac")"

world rust; echo '0 waiting, 1 running, 0 not delivered' >"$W/rust.late"
run_switch --to go --apply
check "work that came in as rust stopped: rust goes back to it, and nothing is copied" "1 rust running 0" "$rc $(marker) $(cat "$W/rust.almanac") $(called ' cp -a ')"

# Started by hand during the copy. Rust's rows would not show it: it may not have written yet.
for side in rust go; do
  world rust; echo $side >"$W/starts"
  run_switch --to go --apply
  check "the $side almanac is started during the copy: never becomes live" "1 switching-to-go 0 1" "$rc $(marker) $(called '^deploy') $(said "a $side almanac container is running")"
done

world rust; touch "$W/lose-rows"
run_switch --to go --apply
dump=$(echo "$RUST"/switches/*/go.sql)
echo 'the store before the switch' >"$dump"
rm "$W/lose-rows"
run_switch --to go --apply
check "finished on a second run: the dump from before the first one is kept" "0 the store before the switch" "$rc $(cat "$dump")"

# Rust runs a one-off while it is meant to be stopped. docker refuses to remove it.
world rust; touch "$W/deploy-fails"
run_switch --to go --apply
echo running >"$W/rust.almanac"; rm "$W/deploy-fails"
run_switch --to go --apply
check "rust was started by hand after the switch: go is not started beside it" "1 0" "$rc $(called '^deploy')"

world rust; : >"$RUST/live-stack"
run_switch --to go --apply
check "an empty live-stack is not taken for rust" "1 0 1" "$rc $(changed) $(said 'live-stack says unreadable')"

# The lock. Its target is the holder's pid and start time.
# shellcheck source=scripts/stacks.sh
source "$here/stacks.sh"
world rust; ln -s "$(process_id $$)" "$RUST/switch.lock"
run_switch --to go --apply
check "another switch is running: refused before it looks at anything" "1 0 1" "$rc $(wc -l <"$LOG" | tr -d ' ') $(said "is running, as process $$")"
sleep 0 & dead=$!; wait $dead
for stale in "$dead Sat Dec 26 00:00:00 2026" "$$ Sat Dec 26 00:00:00 2020" "$dead"; do
  world rust; ln -s "$stale" "$RUST/switch.lock"
  run_switch --to go --apply
  check "the lock [${stale#* }] of a killed run, whose pid may be in use again, does not block" "0 go 0" "$rc $(marker) $(find "$RUST" -name '*.lock*' | wc -l | tr -d ' ')"
done
world rust
# The other switch commits just before this one gets the lock.
cat >"$W/before-lock" <<'EOF'
echo go 20260101t000000z >"$BRINED_ALMANAC_STATE/live-stack"
echo none >"$W/rust.almanac"; echo running >"$W/go.almanac"
EOF
run_switch --to go --apply
check "another switch finished before this one had the lock: acts on what is true now" "0 0 1" "$rc $(changed) $(said 'nothing to do')"

# Ports for rehearsals, reserved long before anything binds them. nc here says that 18702 is in use.
mkdir "$TMP/ports"
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ "$3" = 18702 ]\n' >"$TMP/bin/nc"
chmod +x "$TMP/bin/nc"
ln -s "$dead Sat Dec 26 00:00:00 2020" "$TMP/ports/brined-almanac-port-18703.lock"
cat >"$TMP/reserve" <<'EOF'
source "$1/stacks.sh"
port_locks=$2/ports
port=$(reserve_port 18700)
echo "$port" >"$2/ports/$$"
until [ -e "$2/ports/all" ]; do sleep 0.1; done
release_port "$port"
EOF
for _ in 1 2 3 4 5 6; do bash "$TMP/reserve" "$here" "$TMP" & done
for _ in $(seq 100); do [ "$(find "$TMP/ports" -type f | wc -l)" -lt 6 ] || break; sleep 0.1; done
check "six rehearsals at once: a port each, past the one in use, and a killed run's is free again" \
  "18700 18701 18703 18704 18705 18706" "$(cat "$TMP"/ports/[0-9]* | sort | xargs)"
touch "$TMP/ports/all"
wait
check "six rehearsals at once: every port is released" 0 "$(find "$TMP/ports" -name '*.lock*' | wc -l | tr -d ' ')"

# A throwaway run names everything, and nothing of prod's.
touch "$REPO/compose.prod.yaml" "$REPO/compose.go.prod.yaml" "$REPO/t.yaml"
throwaway() {
  : >"$LOG"
  rc=0
  env BRINED_ALMANAC_SWITCH_RUST_PROJECT=t-rust BRINED_ALMANAC_SWITCH_RUST_FILE=t.yaml BRINED_ALMANAC_SWITCH_RUST_PORT=1 \
    BRINED_ALMANAC_SWITCH_GO_PROJECT=t-go BRINED_ALMANAC_SWITCH_GO_FILE=t.yaml "$@" "$REPO/scripts/switch" --to go --apply >"$TMP/out" 2>"$TMP/err" || rc=$?
}
for bad in BRINED_ALMANAC_SWITCH_GO_FILE= BRINED_ALMANAC_SWITCH_RUST_PROJECT=brined-almanac-prod BRINED_ALMANAC_SWITCH_GO_PROJECT=t-rust \
  BRINED_ALMANAC_SWITCH_GO_FILE=compose.go.prod.yaml "BRINED_ALMANAC_STATE=$HOME/.local/share/brined-almanac"; do
  world rust
  mkdir -p "$HOME/.local/share/brined-almanac"
  throwaway "$bad"
  check "throwaway with [${bad%%=*}] wrong: refused before docker" "1 0 1" "$rc $(wc -l <"$LOG" | tr -d ' ') $(said 'Nothing was touched')"
done
world rust
throwaway
check "throwaway: deploys the throwaway project, and never names prod's" "0 1 0" "$rc $(called '^deploy .*project=t-go') $(called 'project=brined-almanac-\(go-\)\{0,1\}prod')"
world rust
throwaway BRINED_ALMANAC_SWITCH_DIE_AT=load
check "throwaway: dies where it is told to" "137 switching-to-go" "$rc $(marker)"
export BRINED_ALMANAC_SWITCH_DIE_AT=load
world rust
run_switch --to go --apply
check "outside a throwaway run that setting does nothing" "0 go" "$rc $(marker)"
unset BRINED_ALMANAC_SWITCH_DIE_AT

# One docker call fails, each in turn. No run may go on as if it had been answered, and the next one
# has to end where an undisturbed one does. Eight lanes, each in a world of its own, to save time.
lane() {
  local to=$1 from=$2 n=$3
  TMP=$TMP/$to-$n
  W=$TMP/world LOG=$TMP/log RUST=$TMP/rust-state
  export BRINED_ALMANAC_STATE=$RUST BRINED_ALMANAC_GO_STATE=$TMP/go-state
  mkdir "$TMP"
  while :; do
    world "$from"
    echo "$n" >"$W/fail-at"
    run_switch --to "$to" --apply
    [ -e "$W/failed" ] || break
    echo "$n" >>"$TMP/tried"
    # Losing the old container's log is only a warning.
    if [ $rc -eq 0 ] && ! grep -q ' logs ' "$W/failed"; then cat "$W/failed" >>"$TMP/hidden"; fi
    rm "$W/fail-at"
    run_switch --to "$to" --apply
    [ "$rc $(marker) $(cat "$W/$to.almanac") $(cat "$W/$from.almanac")" = "0 $to running none" ] || cat "$W/failed" >>"$TMP/stuck"
    n=$((n + 8))
  done
}
for to in go rust; do
  from=rust; [ $to = go ] || from=go
  for n in 1 2 3 4 5 6 7 8; do (lane $to $from $n) & done
  wait
  tried=$(cat "$TMP/$to"-*/tried | wc -l | tr -d ' ')
  check "to $to: there were docker calls to fail" yes "$([ "$tried" -gt 50 ] && echo yes || echo "only $tried")"
  check "to $to: any one of its $tried docker calls fails: the run fails" "" "$(cat "$TMP/$to"-*/hidden 2>/dev/null)"
  check "to $to: and run again, it finishes" "" "$(cat "$TMP/$to"-*/stuck 2>/dev/null)"
done

[ "$fails" -eq 0 ] || { echo "$fails case(s) failed"; exit 1; }
