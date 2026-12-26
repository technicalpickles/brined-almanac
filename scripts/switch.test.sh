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
echo "deploy $* [live-stack=$(cat "$BRINED_ALMANAC_STATE/live-stack")] [project=${BRINED_ALMANAC_COMPOSE_PROJECT:-}]" >>"$LOG"
[ ! -e "$W/deploy-fails" ] || exit 1
side=rust
[ "${1:-}" != --go ] || side=go
echo running >"$W/$side.almanac"
STUB

cat >"$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >>"$LOG"
[ ! -e "$W/docker-fails" ] || exit 1
side=rust
case "$*" in *go-prod* | *"go123"* | *t-go* | *brined-almanac-go:*) side=go ;; esac
image=brined-almanac:abc1234
[ "$side" = rust ] || image=brined-almanac-go:def5678
other() { [ "$side" = rust ] && echo go || echo rust; }
state=$(cat "$W/$side.almanac")
case "$*" in
  "ps -a --filter "*) [ "$state" = none ] || cat "$W/$side.image" 2>/dev/null || echo "$image" ;;
  "ps -a --no-trunc "*) [ "$state" = none ] || echo "$state $(cat "$W/$side.image" 2>/dev/null || echo "$image") ${side}123" ;;
  "ps -q "*) [ "$state" != running ] || echo "${side}123" ;;
  "inspect --format "*"NetworkSettings"*) echo "net " ;;
  "inspect --format "*) ! grep -q READ_ONLY=0 "$W/$side.env" || echo xx ;;
  "image inspect "*) [ ! -e "$W/$side.noimage" ] ;;
  "volume inspect "*) [ ! -e "$W/$side.novolume" ] ;;
  "run "*sha256sum*) case "$*" in *"cd /go "*) f=go ;; *) f=rust ;; esac; cat "$W/$f.files" ;;
  "run "*" cp -a "*) case "$*" in *"/go/\$f ] || cp"*) cp "$W/go.files" "$W/rust.files" ;; *) cp "$W/rust.files" "$W/go.files" ;; esac ;;
  "run "*) echo tarball ;;
  *" config --format json almanac")
    jq -Rn '{services: {almanac: {environment: ([inputs | split("=") | {(.[0]): .[1]}] | add)}}}' <"$W/$side.env" ;;
  *" ps -q"*" db") echo db123 ;;
  *" stop -t 60 almanac"*) [ "$state" = none ] || echo exited >"$W/$side.almanac" ;;
  *" start almanac") echo running >"$W/$side.almanac" ;;
  *" pg_dump "*) echo "-- $side"; echo "-- PostgreSQL database dump complete" ;;
  *"information_schema.columns"*) cat "$W/$side.schema" ;;
  *"FROM pending"*) cat "$W/$side.unfinished" ;;
  *"pg_stat_activity"*) cat "$W/$side.clients" 2>/dev/null || true ;;
  *"FROM pg_database"*) echo 0 ;;
  *"GROUP BY 1 ORDER BY 1"*) echo 'failed|1' ;;
  *"' runs, '"*) echo "2 runs, 1 applied outbox rows and 3 seen rows; run_seq is at 7" ;;
  *"LEFT JOIN runs"*) printf 'failed\trun-3:0\n' ;;
  *"SELECT last_value FROM run_seq")
    if [ -e "$W/$side.loaded" ]; then echo 1007; else echo 7; fi ;;
  *"COPY (SELECT"*)
    if [ -e "$W/$side.loaded" ] || [ ! -e "$W/$(other).loaded" ] || [ -e "$W/lose-rows" ]; then
      [ ! -e "$W/lose-rows" ] || [ ! -e "$W/$side.loaded" ] || exit 0
      printf 'almanac\tscan\trow-1\tthen\nalmanac\tscan\trow-2\tthen\n'
    else
      printf 'almanac\tscan\trow-1\tthen\nalmanac\tscan\trow-2\tthen\n'
    fi ;;
  *" psql "*" -c "*) ;;
  *" psql "*) cat >"$W/$side.loaded" ;;
esac
STUB
printf '#!/bin/sh\nexit 0\n' >"$TMP/bin/caffeinate"
chmod +x "$TMP/bin/docker" "$TMP/bin/caffeinate" "$REPO/scripts/deploy"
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
  [ "$1" = rust ] || echo go >"$RUST/live-stack"
}
run_switch() {
  : >"$LOG"
  rc=0
  "$REPO/scripts/switch" "$@" >"$TMP/out" 2>"$TMP/err" || rc=$?
}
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
  from=rust deployed='--rollback abc1234'
  if [ $to = go ]; then deployed='--go --rollback def5678'; else from=go; fi
  world $from
  run_switch --to $to --apply
  check "to $to: exits 0, and live-stack says $to" "0 $to" "$rc $(marker)"
  check "to $to: steps in order" "begin drain stop backup export load files verify commit start" \
    "$(sed -n 's/^switch: step \([a-z]*\):.*/\1/p' "$TMP/out" | xargs)"
  check "to $to: deploys the build it had, once live-stack says $to" "deploy $deployed [live-stack=$to] [project=]" "$(grep '^deploy ' "$LOG")"
  check "to $to: both sides dumped" "2 2" "$(find "$RUST/switches" -name '*.sql' | wc -l | tr -d ' ') $(find "$RUST/switches" -name '*.tar' | wc -l | tr -d ' ')"
  check "to $to: nobody else can read the dumps" "" "$(find "$RUST/switches" -type f -perm +077)"
  check "to $to: only $to's store is loaded" "no yes" "$([ -e "$W/$from.loaded" ] && echo yes || echo no) $([ -e "$W/$to.loaded" ] && echo yes || echo no)"
  check "to $to: no lock is left" "" "$(find "$RUST" -name '*lock*')"
  check "to $to: says what was given up on" "1" "$(said 'gave up on')"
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

world rust; touch "$W/deploy-fails"
run_switch --to go --apply
check "deploy fails: go is the live side, and it says nothing files" "1 go 1" "$rc $(marker) $(said 'so nothing files')"
rm "$W/deploy-fails"
run_switch --to go --apply
check "run again: only starts it, and copies nothing over what it holds" "0 start 0" \
  "$rc $(sed -n 's/^switch: step \([a-z]*\):.*/\1/p' "$TMP/out" | xargs) $(called ' cp -a ')"

world rust; ln -s $$ "$RUST/switch.lock"
run_switch --to go --apply
check "another switch is running: refused" "1 0 1" "$rc $(changed) $(said 'another switch is running')"
sleep 0 & dead=$!; wait $dead
rm "$RUST/switch.lock"; ln -s $dead "$RUST/switch.lock"
run_switch --to go --apply
check "a killed switch's lock does not block" "0 go" "$rc $(marker)"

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

[ "$fails" -eq 0 ] || { echo "$fails case(s) failed"; exit 1; }
