#!/usr/bin/env bash
set -euo pipefail

# Runs scripts/deploy inside a throwaway repo, with stub docker, op, curl and av on a temp PATH, so
# nothing real is built, fetched or restarted. The stubs append each call's argv to $TMP/calls.log
# and the test checks what deploy did, and in what order.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin"
LOG=$TMP/calls.log

# The stub's answers come from env vars: DB_ID is the running db's container id (unset: no db
# running), PENDING the pending count, PROD_ID the image id brined-almanac:prod points at, IMAGES
# the "tag id" lines `docker images` prints, PULLER_IDS the same for brined-almanac-puller (unset:
# every puller tag has PROD_ID, so the pairs match), and UP_FAIL, SYNC_CHECK_FAIL, TAG_FAIL (a substring of
# the failing `docker tag` call), MISSING_IMAGE and BUILD_EXIT (the status `docker build` exits with)
# make a call fail. LOGS is what `compose logs` prints, LOGS_FAIL fails it and LOGS_HANG stops it
# answering. NO_PENDING_TABLE is a database no daemon has migrated, PSQL_FAIL makes every query fail,
# BUILD_ADDS is lines that turn up in the Go prod.env while the image builds, and RUST_STARTS starts
# the Rust almanac during that build. AV_ASKS makes av ask a question on stderr and read the answer from stdin. `compose config` reads
# prod.env naively, last line wins; scripts/deploy-compose.test.sh checks compose's own dialect.
cat >"$TMP/bin/docker" <<STUB
#!/usr/bin/env bash
printf 'docker %s [tag=%s]\n' "\$*" "\${BRINED_ALMANAC_TAG:-}" >>"$LOG"
case "\$*" in
  # The Go stack: its prod.env over go-prod.defaults.env, and a throwaway that publishes no port.
  *"compose.go."*" config --format json almanac")
    { printf 'ALMANAC_MODE=dry-run\nALMANAC_READ_ONLY=1\n'; grep -E '^[A-Z_]+=' "\$BRINED_ALMANAC_GO_STATE/prod.env"; } |
      jq -Rn '[inputs | capture("^(?<k>[A-Z_]+)=(?<v>.*)\$") | {(.k): .v}] | add | {services: {almanac: {environment: .}}}' ;;
  *"compose.go."*" config --format json")
    args=" \$*"
    project=\${args##* -p }
    jq -n --arg p "\${project%% *}" --arg s "\$BRINED_ALMANAC_STATE" '{
      name: \$p,
      services: {skift: {}, almanac: {environment: {SKIFT_ADDRESS: "http://skift:8080"}, volumes: [{type: "bind", source: (\$s + "/transcripts")}]}},
      volumes: {pgdata: {name: (\$p + "_pgdata")}}}' ;;
  *" exec -T almanac curl "*) [ -z "\${HEALTHZ_FAIL:-}" ] || exit 22; echo ok ;;
  # Which almanacs run: GO_RUNNING is the ALMANAC settings of the running Go one.
  "ps -q --filter label=com.docker.compose.project=brined-almanac-go-prod "*) [ -z "\${PS_FAIL:-}" ] || exit 1; [ -z "\${GO_RUNNING:-}" ] || echo go123 ;;
  "ps -q --filter "*) [ -z "\${PS_FAIL:-}" ] || exit 1; if [ -n "\${RUST_RUNNING:-}" ] || [ -e "$TMP/rust-started" ]; then echo rust123; fi ;;
  "inspect --format "*" go123") [ "\$GO_RUNNING" != live ] || echo xx ;;
  "image inspect --format {{.Id}} brined-almanac-go:prod") [ -n "\${PROD_ID:-}" ] || exit 1; echo "\$PROD_ID" ;;
  *" config --format json almanac")
    grep -E '^[A-Z_]+=' "\$BRINED_ALMANAC_STATE/prod.env" |
      jq -Rn '[inputs | capture("^(?<k>[A-Z_]+)=(?<v>.*)\$") | {(.k): .v}] | add // {} | {services: {almanac: {environment: .}}}' ;;
  *" config --format json")
    # A throwaway's whole config, as compose renders compose.throwaway.yaml.
    args=" \$*"
    project=\${args##* -p }
    project=\${project%% *}
    jq -n --arg p "\$project" --arg port "\$BRINED_ALMANAC_PORT" --arg s "\$BRINED_ALMANAC_STATE" '{
      name: \$p,
      services: {
        skift: {},
        almanac: {
          environment: {SKIFT_ADDRESS: "http://skift:8080"},
          ports: [{host_ip: "127.0.0.1", published: \$port}],
          volumes: [{type: "bind", source: (\$s + "/transcripts")}]}},
      volumes: {pgdata: {name: (\$p + "_pgdata")}}}' ;;
  *" ps -q --status running db") [ -z "\${DB_ID:-}" ] || echo "\$DB_ID" ;;
  *" exec -T db psql "*)
    [ -z "\${PSQL_FAIL:-}" ] || { echo "psql: error: stub cannot connect" >&2; exit 2; }
    if [ -z "\${NO_PENDING_TABLE:-}" ]; then echo "\${PENDING:-0}"
    elif grep -q "to_regclass('pending')"; then echo none
    else echo 'ERROR:  relation "pending" does not exist' >&2; exit 1; fi ;;
  *" exec -T almanac brined-almanac sync-check") [ -z "\${SYNC_CHECK_FAIL:-}" ] || exit 1 ;;
  *" logs --no-color --timestamps")
    [ -z "\${LOGS_HANG:-}" ] || exec sleep 30
    [ -z "\${LOGS:-}" ] || printf '%s\n' "\$LOGS"
    [ -z "\${LOGS_FAIL:-}" ] || exit 1 ;;
  "build "*)
    [ -z "\${BUILD_ADDS:-}" ] || printf '%s\n' "\$BUILD_ADDS" >>"\$BRINED_ALMANAC_GO_STATE/prod.env"
    [ -z "\${RUST_STARTS:-}" ] || : >"$TMP/rust-started"
    [ -z "\${BUILD_RUNS:-}" ] || eval "\$BUILD_RUNS"
    exit "\${BUILD_EXIT:-0}" ;;
  *" up -d --wait"*)
    # The deploy that runs this holds the lock, or took it over from the switch that called it.
    lock=\$(readlink "\$BRINED_ALMANAC_STATE/switch.lock")
    if [ -z "\$lock" ]; then echo free
    elif [ "\$lock" = "\${BRINED_ALMANAC_SWITCH_LOCK:-}" ]; then echo "still the caller's"
    elif [ -n "\${BRINED_ALMANAC_SWITCH_LOCK:-}" ]; then echo taken over
    else echo held; fi >"$TMP/lock-at-up"
    [ -z "\${UP_FAIL:-}" ] || exit 1 ;;
  "image inspect --format {{.Id}} brined-almanac:prod") [ -n "\${PROD_ID:-}" ] || exit 1; echo "\$PROD_ID" ;;
  "image inspect --format {{.Id}} brined-almanac-puller:"*)
    if [ -n "\${PULLER_IDS:-}" ]; then
      args="\$*"
      printf '%s\n' "\$PULLER_IDS" | awk -v t="\${args##*puller:}" '\$1 == t { print \$2; found = 1 } END { exit !found }'
    else
      [ -n "\${PROD_ID:-}" ] || exit 1; echo "\$PROD_ID"
    fi ;;
  "image inspect "*) [ -z "\${MISSING_IMAGE:-}" ] || [[ "\$*" != *"\$MISSING_IMAGE"* ]] || exit 1 ;;
  "images "*) [ -z "\${IMAGES:-}" ] || printf '%s\n' "\$IMAGES" ;;
  "tag "*) [ -z "\${TAG_FAIL:-}" ] || [[ "\$*" != *"\$TAG_FAIL"* ]] || exit 1 ;;
esac
exit 0
STUB

cat >"$TMP/bin/op" <<STUB
#!/usr/bin/env bash
printf 'op %s\n' "\$*" >>"$LOG"
case "\$1" in
  document)
    out=
    while [ \$# -gt 0 ]; do [ "\$1" = --out-file ] && out=\$2; shift; done
    echo 'tiers = []' >"\$out" ;;
  run)
    shift
    while [ "\$1" != -- ]; do shift; done
    shift
    exec "\$@" ;;
  *) echo "op stub: unexpected: \$*" >&2; exit 1 ;;
esac
STUB

cat >"$TMP/bin/curl" <<STUB
#!/usr/bin/env bash
printf 'curl %s\n' "\$*" >>"$LOG"
[ -z "\${HEALTHZ_FAIL:-}" ] || exit 22
echo '{"ok":true}'
STUB

# av inject +NAME -- cmd args...: sets NAME and runs cmd.
cat >"$TMP/bin/av" <<STUB
#!/usr/bin/env bash
printf 'av %s\n' "\$*" >>"$LOG"
if [ -n "\${AV_ASKS:-}" ]; then
  printf 'av: approve? ' >&2
  read -r answer
  printf 'av answered %s\n' "\$answer" >>"$LOG"
fi
name=\${2#+}
shift 3
export "\$name=stub-token"
exec "\$@"
STUB
chmod +x "$TMP/bin"/*

# A repo with just what deploy touches. git ignores the user's config here, so the fixture repo
# never asks for a signature.
REPO=$TMP/repo
mkdir -p "$REPO/scripts" "$REPO/checks/hosts" "$REPO/puller"
cp "$here/deploy" "$here/stacks.sh" "$REPO/scripts/"
printf '#!/bin/sh\nprintf "collect %%s\\n" "$*" >>"%s"\n' "$LOG" >"$REPO/checks/collect"
printf '#!/bin/sh\nprintf "install-host-state\\n" >>"%s"\n' "$LOG" >"$REPO/scripts/install-host-state"
chmod +x "$REPO/checks/collect" "$REPO/scripts/install-host-state"
: >"$REPO/checks/hosts/mac.conf"
: >"$REPO/Containerfile"
: >"$REPO/puller/Containerfile"
: >"$REPO/compose.prod.yaml"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
git -C "$REPO" init -q -b main
git -C "$REPO" add -A
git -C "$REPO" commit -q -m fixture

SHA=$(git -C "$REPO" rev-parse --short HEAD)
STATE_DIR=$TMP/state
export BRINED_ALMANAC_STATE=$STATE_DIR
export BRINED_ALMANAC_OP_TOKEN=stub-token
export PATH="$TMP/bin:$PATH"
# deploy logs under HOME, so the real one is never touched.
export HOME=$TMP/home
mkdir -p "$HOME"
unset BRINED_ALMANAC_DEPLOY_LOG

# state [mode-line]: a state dir whose prod.env carries the given lines (default: live).
state() {
  rm -rf "$STATE_DIR"
  mkdir -p "$STATE_DIR/transcripts"
  : >"$STATE_DIR/known_hosts"
  printf '%s\n' "${@:-ALMANAC_MODE=live}" >"$STATE_DIR/prod.env"
  echo 'SKIFT_ADDRESS=http://skift.invalid' >>"$STATE_DIR/prod.env"
}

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

# run_deploy [args...]: runs from the repo; rc, stdout and stderr land in $rc, $TMP/out, $TMP/err.
cwd=$REPO
# shellcheck disable=SC2119,SC2120
run_deploy() {
  : >"$LOG"
  rc=0
  (cd "$cwd" && "$REPO/scripts/deploy" "$@") >"$TMP/out" 2>"$TMP/err" || rc=$?
  cat "$TMP/out" "$TMP/err" >>"$TMP/all-said"
}
called() { grep -c -- "$1" "$LOG" || true; }

# Calls other than the read-only `compose config` the mode guard makes.
acted() { grep -vc ' config --format json almanac ' "$LOG" || true; }

# mode-guard: refuses before any build, vault call or other docker call, and says where it looked.
for bad in 'ALMANAC_MODE=Live' 'ALMANAC_MODE=lve' 'ALMANAC_MODE=dry-run' 'ALMANAC_MODE=' 'ALMANAC_MODE=live-ish'; do
  state "$bad"
  run_deploy
  check "mode [$bad]: refused before docker, op and collect" "1 0" "$rc $(acted)"
  check "mode [$bad]: names the file it read" "1" "$(grep -c "$STATE_DIR/prod.env" "$TMP/err" || true)"
done

state 'PULL_HOST=h'
run_deploy
check "mode missing: refused, says missing" "1 0 1" "$rc $(acted) $(grep -c 'is missing\|empty-or-missing' "$TMP/err" || true)"

state
run_deploy
check "mode: deploy asks compose for the almanac's environment" "1" "$(called '^docker compose -f compose.prod.yaml -p brined-almanac-prod config --format json almanac ')"

# One live almanac at a time: Rust's deploy looks for a live Go one as Go's looks for Rust's.
state
export GO_RUNNING=live
run_deploy
check "beside a live Go almanac: refused before a build" "1 0 1" "$rc $(called '^docker build') $(grep -c 'file everything twice' "$TMP/err" || true)"
run_deploy --rollback abc1234
check "rollback beside a live Go almanac: refused before up" "1 0" "$rc $(called ' up -d')"
export GO_RUNNING=read-only
run_deploy
check "beside a read-only Go almanac: deploys" "0" "$rc"
unset GO_RUNNING
export PS_FAIL=1
run_deploy
check "docker cannot say whether Go runs live: refused" "1 0" "$rc $(called '^docker build')"
unset PS_FAIL
state
run_deploy
check "asked again after the build, right before the up" "ask build ask up " \
  "$(sed -n -e 's/^docker ps -q --filter label=com.docker.compose.project=brined-almanac-go-prod.*/ask/p' -e 's/^docker build.*/build/p' -e 's/^docker compose.* up -d --wait.*/up/p' "$LOG" | uniq | tr '\n' ' ')"
# A Go that is meant to be live and is down is still the one that holds what was filed.
for live in go switching-to-go switching-to-rust golang; do
  state
  echo "$live 20261228t010203z" >"$STATE_DIR/live-stack"
  run_deploy
  check "live-stack [$live]: refused before a build, and names the way back" "1 0 1" "$rc $(called '^docker build') $(grep -c 'scripts/switch --to rust' "$TMP/err" || true)"
done
state
: >"$STATE_DIR/live-stack"
run_deploy
check "live-stack []: an empty one is not taken for rust" "1 0 1" "$rc $(called '^docker build') $(grep -c 'live-stack says unreadable' "$TMP/err" || true)"
state
echo golang >"$STATE_DIR/live-stack"
run_deploy --db-only
check "live-stack [golang]: the db alone still comes up, since it files nothing" "0" "$rc"
state
echo rust >"$STATE_DIR/live-stack"
run_deploy
check "live-stack [rust]: deploys" "0" "$rc"
# A switch to Go that commits while the image builds.
state
export BUILD_RUNS="echo go 20261228t010203z >'$STATE_DIR/live-stack'"
run_deploy
check "a switch to go during the build: refused before up" "1 1 0" "$rc $(called '^docker build.*puller') $(called ' up -d')"
unset BUILD_RUNS

# The switch lock, from the last look at the other side until the stack is up. Until then a switch
# may run, and after it none may.
# shellcheck source=scripts/stacks.sh
source "$here/stacks.sh"
held_during_up() { cat "$TMP/lock-at-up" 2>/dev/null; rm -f "$TMP/lock-at-up"; }
state
run_deploy
check "lock: held while up waits on op, and gone afterwards" "0 held no" "$rc $(held_during_up) $([ -L "$STATE_DIR/switch.lock" ] && echo yes || echo no)"
state
export UP_FAIL=1
run_deploy
check "lock: gone after a deploy that failed" "1 no" "$rc $([ -L "$STATE_DIR/switch.lock" ] && echo yes || echo no)"
unset UP_FAIL
state
ln -s "$(process_id $$)" "$STATE_DIR/switch.lock"
run_deploy
check "lock: a switch is running: refused before up, and its lock stays" "1 0 1 yes" \
  "$rc $(called ' up -d') $(grep -c "is running, as process $$, so nothing was started" "$TMP/err" || true) $([ -L "$STATE_DIR/switch.lock" ] && echo yes || echo no)"
run_deploy --db-only
check "lock: a switch is running: the db alone still comes up" "0" "$rc"
BRINED_ALMANAC_SWITCH_LOCK=$(process_id $$)
export BRINED_ALMANAC_SWITCH_LOCK
run_deploy --rollback abc1234
check "lock: the switch's own deploy takes it over, so a killed switch does not free it under this one" "0 taken over no" \
  "$rc $(held_during_up) $([ -L "$STATE_DIR/switch.lock" ] && echo yes || echo no)"
state
ln -s "1 Sat Dec 26 00:00:00 2020" "$STATE_DIR/switch.lock"
run_deploy
check "lock: a killed run's does not block, and neither does an old BRINED_ALMANAC_SWITCH_LOCK" "0" "$rc"
ln -s "$(process_id $$)" "$STATE_DIR/switch.lock"
BRINED_ALMANAC_SWITCH_LOCK="1 Sat Dec 26 00:00:00 2020"
run_deploy
check "lock: only the caller's own is taken over" "1 0" "$rc $(called ' up -d')"
rm "$STATE_DIR/switch.lock"
unset BRINED_ALMANAC_SWITCH_LOCK
rm -f "$TMP/lock-at-up"

# deploy-promote-after-healthy
state
run_deploy
check "healthy: exits 0" "0" "$rc"
check "healthy: every compose call names the project, so a .env cannot move it" "0" \
  "$(grep '^docker compose ' "$LOG" | grep -vc '^docker compose -f compose.prod.yaml -p brined-almanac-prod ' || true)"
check "healthy: builds under the sha only, never :prod" "2 0" "$(called "^docker build.* -t brined-almanac[a-z-]*:$SHA ") $(called '^docker build.*:prod')"
check "healthy: up runs on the sha" "1" "$(called "^docker compose.* up -d --wait.*\[tag=$SHA\]")"
check "healthy: sync-check runs on the sha" "1" "$(called "^docker compose.* exec -T almanac brined-almanac sync-check \[tag=$SHA\]")"
check "healthy: both :prod tags move to the sha" "1 1" \
  "$(called "^docker tag brined-almanac:$SHA brined-almanac:prod") $(called "^docker tag brined-almanac-puller:$SHA brined-almanac-puller:prod")"
order=$(sed -n -e 's/^docker compose.* up -d --wait.*/up/p' -e 's/^curl .*healthz.*/healthz/p' -e 's/^docker compose.* sync-check.*/sync-check/p' -e 's/^docker tag .*/tag/p' "$LOG" | tr '\n' ' ')
check "healthy: up, healthz, sync-check, then the tags" "up healthz sync-check tag tag " "$order"

# A failure names the build :prod is on as the way back; it is the SHA tag sharing :prod's image id.
export PROD_ID=sha256:old IMAGES=$'prod sha256:old\nabc1234 sha256:old\nzzz9999 sha256:other'

state
export HEALTHZ_FAIL=1
run_deploy
check "healthz fails: exit 1" "1" "$rc"
check "healthz fails: :prod is not moved" "0" "$(called '^docker tag ')"
check "healthz fails: says :prod stayed and names the sha to roll back to" "1 1" "$(grep -c ':prod stays' "$TMP/err" || true) $(grep -c -e '--rollback abc1234' "$TMP/err" || true)"
unset HEALTHZ_FAIL

state
export UP_FAIL=1
run_deploy
check "up --wait fails: exit 1, no healthz, :prod is not moved" "1 0 0" "$rc $(called '^curl ') $(called '^docker tag ')"
check "up --wait fails: names the sha and says containers may be on the new tag" "1 1" \
  "$(grep -c -e '--rollback abc1234' "$TMP/err" || true) $(grep -c "may already be on $SHA" "$TMP/err" || true)"
unset UP_FAIL

state
export SYNC_CHECK_FAIL=1
run_deploy
check "sync-check fails: exit 1, :prod is not moved" "1 0" "$rc $(called '^docker tag ')"
check "sync-check fails: names the sha to roll back to" "1" "$(grep -c -e '--rollback abc1234' "$TMP/err" || true)"
unset SYNC_CHECK_FAIL

state
export TAG_FAIL=brined-almanac-puller:prod
run_deploy
check "second tag fails: exit 1, says which tag moved and which did not" "1 1" \
  "$rc $(grep -c "brined-almanac:prod now points at $SHA, but brined-almanac-puller:prod did not move" "$TMP/err" || true)"
export TAG_FAIL=' brined-almanac:prod'
run_deploy
check "first tag fails: exit 1, says neither moved" "1 0 1" \
  "$rc $(called '^docker tag brined-almanac-puller') $(grep -c 'neither :prod tag moved' "$TMP/err" || true)"
unset TAG_FAIL

# A hand retag can leave a puller that is not :prod's; such a candidate is not offered.
export IMAGES=$'prod sha256:old\nabc1234 sha256:old\ndef5678 sha256:old'
export PULLER_IDS=$'prod p1\nabc1234 p2\ndef5678 p1'
state
export HEALTHZ_FAIL=1
run_deploy
check "puller mismatch: hint skips the sha whose puller differs from :prod's" "1 0" \
  "$(grep -c -e '--rollback def5678' "$TMP/err" || true) $(grep -c -e '--rollback abc1234' "$TMP/err" || true)"
export PULLER_IDS=$'prod p1\nabc1234 p2\ndef5678 p3'
run_deploy
check "puller mismatch: no sha matches both, so the hint says where to look" "1" "$(grep -c -e '--rollback <earlier sha' "$TMP/err" || true)"
unset HEALTHZ_FAIL PULLER_IDS

# On a rollback the :prod build is the newer one: name it as such, and offer no --rollback hint.
export IMAGES=$'prod sha256:new\nzzz9999 sha256:new\nabc1234 sha256:old' PROD_ID=sha256:new
for fail in HEALTHZ_FAIL UP_FAIL SYNC_CHECK_FAIL; do
  state
  export "$fail=1"
  run_deploy --rollback abc1234
  check "rollback, $fail: names the build rolled back from, with no hint" "1 1 0 0" \
    "$rc $(grep -c 'so :prod stays on the build you rolled back from (zzz9999)' "$TMP/err" || true) $(grep -c -e '--rollback' "$TMP/err" || true) $(grep -c 'earlier build' "$TMP/err" || true)"
  unset "$fail"
done
export PROD_ID=sha256:old

unset PROD_ID IMAGES
state
export HEALTHZ_FAIL=1
run_deploy
check "no :prod yet: the hint says where to find a sha" "1" "$(grep -c -e '--rollback <earlier sha' "$TMP/err" || true)"
unset HEALTHZ_FAIL

state
run_deploy --db-only
check "db-only: builds under the sha, moves nothing" "0 0" "$rc $(called '^docker tag ')"

# The tasks address is read from compose's config like the mode: refused with neither, before docker does anything else.
for env in 'ALMANAC_MODE=live' $'ALMANAC_MODE=live\nSKIFT_ADDRESS=' $'ALMANAC_MODE=live\nTASKCHAMPION_SYNC_URL='; do
  state
  printf '%s\n' "$env" >"$STATE_DIR/prod.env"
  run_deploy
  check "address [${env//$'\n'/ }]: refused before docker, op and collect" "1 1 0" \
    "$rc $(grep -c 'no TASKCHAMPION_SYNC_URL or SKIFT_ADDRESS' "$TMP/err" || true) $(acted)"
done
state
printf '%s\n' 'ALMANAC_MODE=live' 'TASKCHAMPION_SYNC_URL=https://tc.invalid' >"$STATE_DIR/prod.env"
run_deploy
check "address: TASKCHAMPION_SYNC_URL alone passes" "0" "$rc"

# pending-guard: a running db with pending events refuses deploy and rollback alike (almanac#10).
export DB_ID=db123 PENDING=3
state
run_deploy
check "pending: deploy refuses before building" "1 0 1" "$rc $(called '^docker build') $(grep -c '3 event(s) wait' "$TMP/err" || true)"
run_deploy --allow-pending
check "pending: --allow-pending deploys" "0 1" "$rc $(called "^docker tag brined-almanac:$SHA brined-almanac:prod")"
run_deploy --rollback abc1234
check "pending: rollback refuses before up" "1 0 1" "$rc $(called ' up -d') $(grep -c '3 event(s) wait' "$TMP/err" || true)"
run_deploy --rollback abc1234 --allow-pending
check "pending: rollback --allow-pending rolls back" "0 1" "$rc $(called '^docker tag brined-almanac:abc1234 brined-almanac:prod')"
export PENDING=0
run_deploy --rollback abc1234
check "pending: none pending, rollback queries and proceeds" "0 1" "$rc $(called 'exec -T db psql')"

# A first deploy that never got to migrate leaves a db with no pending table: nothing is pending.
saved_prod_id=${PROD_ID:-}
unset PROD_ID
export NO_PENDING_TABLE=1
for args in '' --allow-pending '--rollback abc1234'; do
  state
  # shellcheck disable=SC2086
  run_deploy $args
  check "pending [$args]: no table yet counts as none, and deploys" "0 1" "$rc $(grep -c 'deploy: 0 pending event(s)' "$TMP/out" || true)"
done

# With a :prod build the stack ran before, so an empty store is a lost one.
export PROD_ID=sha256:old
for args in '' '--rollback abc1234'; do
  state
  # shellcheck disable=SC2086
  run_deploy $args
  check "lost store [$args]: refuses before build and up, and names restore" "1 0 0 1" \
    "$rc $(called '^docker build') $(called ' up -d') $(grep -c 'store is empty.*scripts/restore lost-volume --lost-at <time> <dump>,' "$TMP/err" || true)"
done
for args in --allow-pending --db-only; do
  state
  run_deploy "$args"
  check "lost store [$args]: goes on" "0" "$rc"
done
unset PROD_ID NO_PENDING_TABLE
[[ -z $saved_prod_id ]] || export PROD_ID=$saved_prod_id

# A dir that cannot be entered must be refused, not looped over.
# shellcheck disable=SC2016
check "shared state: a dir that cannot be entered counts as shared" "0" \
  "$(timeout 10 bash -c 'source "$1/stacks.sh"; cd() { return 1; }; shares_rust_state "$2" /nonexistent' _ "$here" "$TMP" >/dev/null 2>&1; echo $?)"
export PSQL_FAIL=1
for args in '' --allow-pending; do
  state
  # shellcheck disable=SC2086
  run_deploy $args
  check "pending [$args]: any other psql error stops before building, and shows" "yes 0 1" \
    "$([ "$rc" -ne 0 ] && echo yes) $(called '^docker build') $(grep -c 'stub cannot connect' "$TMP/err" || true)"
done
unset PSQL_FAIL DB_ID PENDING

# --rollback
state
run_deploy --rollback abc1234
check "rollback: exits 0 with no build, and no pending query when no db runs" "0 0 0" "$rc $(called '^docker build') $(called 'exec -T db psql')"
check "rollback: up runs on the old tag" "1" "$(called '^docker compose.* up -d --wait.*\[tag=abc1234\]')"
check "rollback: sync-check runs on the old tag" "1" "$(called '^docker compose.* exec -T almanac brined-almanac sync-check \[tag=abc1234\]')"
check "rollback: :prod moves to the old tag, after healthz" "1 1" \
  "$(called '^docker tag brined-almanac:abc1234 brined-almanac:prod') $(called '^docker tag brined-almanac-puller:abc1234 brined-almanac-puller:prod')"

# As scripts/switch calls it.
state
export MISSING_IMAGE=brined-almanac-puller:abc1234
run_deploy --rollback abc1234 --keep-puller
check "rollback --keep-puller: ups all but the puller, and needs no puller image of that tag" "0 1" \
  "$rc $(called '^docker compose.* up -d --wait db almanac backup \[tag=abc1234\]')"
check "rollback --keep-puller: the puller's :prod stays" "1 0" "$(called '^docker tag brined-almanac:abc1234 brined-almanac:prod') $(called '^docker tag brined-almanac-puller')"
unset MISSING_IMAGE
for args in '--keep-puller' '--go --rollback abc1234 --keep-puller'; do
  # shellcheck disable=SC2086
  run_deploy $args
  check "[$args]: rejected before anything runs" "2 0" "$rc $(wc -l <"$LOG" | tr -d ' ')"
done

state
export SYNC_CHECK_FAIL=1
run_deploy --rollback abc1234
check "rollback: failing sync-check leaves :prod alone" "1 0" "$rc $(called '^docker tag ')"
unset SYNC_CHECK_FAIL

state
export MISSING_IMAGE=brined-almanac-puller:abc1234
run_deploy --rollback abc1234
check "rollback: a missing image refuses before up" "1 0 0" "$rc $(called ' up -d') $(called '^docker tag ')"
unset MISSING_IMAGE

state
export HEALTHZ_FAIL=1
run_deploy --rollback abc1234
check "rollback: failing healthz leaves :prod alone" "1 0" "$rc $(called '^docker tag ')"
unset HEALTHZ_FAIL

state 'ALMANAC_MODE=dry-run'
run_deploy --rollback abc1234
check "rollback: the mode guard applies too" "1 0" "$rc $(called ' up -d')"

state
for bad in prod 'a b' '../x' '-x'; do
  run_deploy --rollback "$bad"
  check "rollback [$bad]: rejected before anything runs" "2 0" "$rc $(wc -l <"$LOG" | tr -d ' ')"
done
run_deploy --rollback abc1234 --db-only
check "rollback: refuses --db-only" "2" "$rc"
run_deploy --rollback abc1234 --tag x
check "rollback: refuses --tag" "2" "$rc"

# works from any cwd
state
cwd=/
run_deploy
check "from /: deploys and promotes" "0 1" "$rc $(called "^docker tag brined-almanac:$SHA brined-almanac:prod")"
check "from /: builds read the repo's Containerfiles" "2" "$(called '^docker build -f ')"

state
cwd=$TMP
unset BRINED_ALMANAC_OP_TOKEN
run_deploy
check "from outside the repo, no token: av re-execs it and it deploys" "0 1" "$rc $(called '^av inject +BRINED_ALMANAC_OP_TOKEN')"
export BRINED_ALMANAC_OP_TOKEN=stub-token

state
cwd=$REPO/scripts
run_deploy --rollback abc1234
check "from scripts/: rollback works" "0" "$rc"

# The deploy log: kept by default, mode 0600, both streams, and each stream still where it was.
export PROD_ID=sha256:old IMAGES=$'prod sha256:old\nabc1234 sha256:old'
LOG_DIR=$HOME/.local/state/brined-almanac/deploy
mode_of() { [ -n "$(find "$1" -prune -perm 600)" ] && echo 600 || echo not-600; }
# fresh: a new state dir and no earlier deploy logs.
fresh() {
  state
  rm -rf "$HOME/.local/state"
}
deploy_log() { cat "$LOG_DIR"/*.log; }

fresh
export LOGS='daemon line one'
run_deploy
logfile=$(echo "$LOG_DIR"/*.log)
check "deploy log: written by default, 0600, and named on stdout" "0 600 1" \
  "$rc $(mode_of "$logfile") $(grep -c "deploy: logging to $logfile" "$TMP/out" || true)"
check "deploy log: has what deploy said on stdout and on stderr" "1 1" \
  "$(deploy_log | grep -c "healthy, so brined-almanac:prod" || true) $(deploy_log | grep -c "warning, deploying from branch\|no picklelab report was fetched" || true)"
check "deploy log: stderr is still stderr, not stdout" "1 0" \
  "$(grep -c 'no picklelab report was fetched' "$TMP/err" || true) $(grep -c 'no picklelab report was fetched' "$TMP/out" || true)"
order=$(sed -nE 's/^deploy: waiting on (docker build of brined-almanac:|docker build of brined-almanac-puller|op to fetch|op and docker compose up|\/healthz|sync-check).*/\1/p' "$TMP/out" | tr '\n' ' ')
check "waiting: says what each blocking step waits on, in order" \
  "op to fetch docker build of brined-almanac: docker build of brined-almanac-puller op and docker compose up /healthz sync-check " "$order"

# The containers' logs are saved before up can replace them.
saved=$(echo "$STATE_DIR"/logs/*-before-"$SHA".log)
check "daemon logs: saved under the state dir, 0600, and kept out of the deploy log" "600 daemon line one 0" \
  "$(mode_of "$saved") $(cat "$saved") $(deploy_log | grep -c 'daemon line one' || true)"
check "daemon logs: read before up replaces containers" "logs up " \
  "$(sed -n -e 's/^docker compose.* logs --no-color.*/logs/p' -e 's/^docker compose.* up -d --wait.*/up/p' "$LOG" | tr '\n' ' ')"

fresh
run_deploy --rollback abc1234
check "daemon logs: a rollback saves them too" "0 1" "$rc $(find "$STATE_DIR/logs" -name '*-before-abc1234.log' | wc -l | tr -d ' ')"

fresh
run_deploy --db-only
check "daemon logs: --db-only saves them before it starts db" "0 1" "$rc $(find "$STATE_DIR/logs" -name '*.log' | wc -l | tr -d ' ')"

fresh
unset LOGS
run_deploy
check "daemon logs: nothing running leaves no empty file" "0 0" "$rc $(find "$STATE_DIR/logs" -type f | wc -l | tr -d ' ')"

# Saving them never fails or blocks a deploy.
fresh
export LOGS_FAIL=1
run_deploy
check "daemon logs: compose logs fails: deploy goes on and says so" "0 1" "$rc $(grep -c 'docker compose logs failed' "$TMP/err" || true)"
unset LOGS_FAIL

fresh
export LOGS_HANG=1 BRINED_ALMANAC_LOGS_TIMEOUT=1
started=$SECONDS
run_deploy
check "daemon logs: compose logs hangs: deploy gives up on it and goes on" "0 1 yes" \
  "$rc $(grep -c 'took over 1s' "$TMP/err" || true) $( ((SECONDS - started < 20)) && echo yes || echo no)"
unset LOGS_HANG BRINED_ALMANAC_LOGS_TIMEOUT

fresh
: >"$STATE_DIR/logs"
run_deploy
check "daemon logs: an unwritable dir warns and deploys" "0 1" "$rc $(grep -c "containers' logs are not kept" "$TMP/err" || true)"

# The exit status is the deploy's, not tee's.
fresh
export BUILD_EXIT=7
run_deploy
check "exit status: a failing step's status comes through the log pipe" "7 0" "$rc $(called '^docker compose.* up -d')"
unset BUILD_EXIT

fresh
export HEALTHZ_FAIL=1
run_deploy
check "exit status: a failed deploy exits 1, and its log says why" "1 1" "$rc $(deploy_log | grep -c '/healthz failed' || true)"
unset HEALTHZ_FAIL

# A prompt that reads stdin is still answerable through the tee.
fresh
export AV_ASKS=1
OP_WAS=$BRINED_ALMANAC_OP_TOKEN
unset BRINED_ALMANAC_OP_TOKEN
run_deploy <<<'yes'
check "prompts: av reads its answer from stdin, and the question shows and is logged" "0 1 1 1" \
  "$rc $(called '^av answered yes$') $(grep -c 'av: approve?' "$TMP/err" || true) $(deploy_log | grep -c 'av: approve?' || true)"
check "waiting: names the av approval before asking" "1" "$(grep -c 'waiting on av to hand over' "$TMP/out" || true)"
export BRINED_ALMANAC_OP_TOKEN=$OP_WAS
unset AV_ASKS

# No log is no reason to stop.
fresh
mkdir -p "$HOME/.local/state"
: >"$HOME/.local/state/brined-almanac"
run_deploy
check "deploy log: unwritable: warns once and deploys" "0 1 1" \
  "$rc $(grep -c 'so this run keeps no log' "$TMP/err" || true) $(grep -c 'healthy, so brined-almanac:prod' "$TMP/out" || true)"
rm -rf "$HOME/.local/state"
unset PROD_ID IMAGES

# Throwaway runs. HOME already points at a temp dir, so the checks against prod's state dir have one
# to look at.
cwd=$REPO
: >"$REPO/compose.throwaway.yaml"
git -C "$REPO" add -A
git -C "$REPO" commit -q -m throwaway
SHA=$(git -C "$REPO" rev-parse --short HEAD)
PROD_STATE=$HOME/.local/share/brined-almanac
mkdir -p "$PROD_STATE/transcripts"
unset BRINED_ALMANAC_OP_TOKEN

# throwaway [NAME=VALUE | NAME]... -- [deploy args...]: a complete throwaway setup, changed by
# the overrides; a bare NAME unsets it.
throwaway() {
  export BRINED_ALMANAC_COMPOSE_PROJECT=drill BRINED_ALMANAC_COMPOSE_FILE=compose.throwaway.yaml \
    BRINED_ALMANAC_PORT=18788 BRINED_ALMANAC_STATE=$STATE_DIR
  while [ "$1" != -- ]; do
    case $1 in
      *=*) export "${1?}" ;;
      *) unset "$1" ;;
    esac
    shift
  done
  shift
  run_deploy "$@"
  unset BRINED_ALMANAC_COMPOSE_PROJECT BRINED_ALMANAC_COMPOSE_FILE BRINED_ALMANAC_PORT
  export BRINED_ALMANAC_STATE=$STATE_DIR
}
throwaway_state() {
  state
  echo '# none' >"$STATE_DIR/tiers.toml"
}

throwaway_state
export PROD_ID=sha256:old IMAGES=$'prod sha256:old\nabc1234 sha256:old'
throwaway --
check "throwaway: deploys with no av, op, collector or LaunchAgent" "0 0 0 0 0" \
  "$rc $(called '^av ') $(called '^op ') $(called '^collect ') $(called '^install-host-state')"
check "throwaway: moves no tag, and never names a :prod image" "0 0" "$(called '^docker tag ') $(called ':prod')"
check "throwaway: builds both images under the project's own tag" "2 2" \
  "$(called '^docker build ') $(called "^docker build .* -t brined-almanac[a-z-]*:drill-$SHA ")"
check "throwaway: every compose call names its file and project" "0" \
  "$(grep '^docker compose ' "$LOG" | grep -vc '^docker compose -f compose.throwaway.yaml -p drill ' || true)"
check "throwaway: healthz on its own port, sync-check still runs" "1 0 1" \
  "$(called '^curl .*127.0.0.1:18788/healthz') $(called ':8788') $(called 'sync-check')"
check "throwaway: the state dir's tiers.toml is left alone" "# none" "$(cat "$STATE_DIR/tiers.toml")"

throwaway -- --db-only
check "throwaway --db-only: starts db alone in the project" "0 1 0" \
  "$rc $(called '^docker compose -f compose.throwaway.yaml -p drill up -d --wait db ') $(called 'sync-check')"

throwaway -- --rollback drill-old --allow-pending
check "throwaway --rollback: up on the old tag, no build, no tag moved" "0 1 0 0" \
  "$rc $(called '^docker compose .* -p drill up -d --wait.*\[tag=drill-old\]') $(called '^docker build') $(called '^docker tag ')"

export HEALTHZ_FAIL=1
throwaway --
check "throwaway, healthz fails: exit 1, and offers no prod sha to roll back to" "1 0" "$rc $(grep -c 'abc1234' "$TMP/err" || true)"
unset HEALTHZ_FAIL PROD_ID IMAGES

# Each half-configured run is refused before anything runs: no docker, av, op or curl call.
ln -s "$PROD_STATE" "$TMP/link-to-prod"
mkdir -p "$PROD_STATE/nested"
refused() {
  local name=$1 says=$2
  shift 2
  throwaway "$@"
  check "throwaway refused: $name" "1 0 1" "$rc $(wc -l <"$LOG" | tr -d ' ') $(grep -c -- "$says" "$TMP/err" || true)"
}
refused "no project" "would use prod's project" BRINED_ALMANAC_COMPOSE_PROJECT --
refused "an empty project" "would use prod's project" BRINED_ALMANAC_COMPOSE_PROJECT= --
refused "prod's project" "is prod's project" BRINED_ALMANAC_COMPOSE_PROJECT=brined-almanac-prod --
refused "no compose file" "would use compose.prod.yaml" BRINED_ALMANAC_COMPOSE_FILE --
refused "prod's compose file" "is compose.prod.yaml" BRINED_ALMANAC_COMPOSE_FILE=./compose.prod.yaml --
refused "no port" "not a port" BRINED_ALMANAC_PORT --
refused "prod's port" "prod's port" BRINED_ALMANAC_PORT=8788 --
refused "no state dir" "would use prod's state dir" BRINED_ALMANAC_STATE --
refused "prod's state dir" "is prod's state dir" "BRINED_ALMANAC_STATE=$PROD_STATE" --
refused "a dir inside prod's state dir" "or inside it" "BRINED_ALMANAC_STATE=$PROD_STATE/nested" --
refused "a symlink to prod's state dir" "is prod's state dir" "BRINED_ALMANAC_STATE=$TMP/link-to-prod" --
refused "a tag that a prod build could have" "could overwrite a prod build" -- --tag abc1234
refused "only a port set" "would use prod's project" BRINED_ALMANAC_COMPOSE_PROJECT BRINED_ALMANAC_COMPOSE_FILE BRINED_ALMANAC_STATE --
refused "--rollback with prod's state dir" "is prod's state dir" "BRINED_ALMANAC_STATE=$PROD_STATE" -- --rollback abc1234
rm "$STATE_DIR/tiers.toml"
ln -s "$PROD_STATE/tiers.toml" "$STATE_DIR/tiers.toml"
refused "a symlink in the state dir" "tiers.toml is a symlink" --
rm "$STATE_DIR/tiers.toml"
rm -rf "$STATE_DIR/logs"
ln -s "$PROD_STATE" "$STATE_DIR/logs"
refused "a symlinked logs dir" "logs is a symlink" --
rm "$STATE_DIR/logs"

state
throwaway --
check "throwaway: a state dir without tiers.toml is refused before docker" "1 0 1" \
  "$rc $(wc -l <"$LOG" | tr -d ' ') $(grep -c 'missing in .*: tiers.toml' "$TMP/err" || true)"

# The Go stack: `--go`. The same steps, with one image, health asked inside the container, a state
# dir of its own, and nothing that belongs to the Rust stack touched.
: >"$REPO/go.Containerfile"
: >"$REPO/compose.go.prod.yaml"
: >"$REPO/compose.go.throwaway.yaml"
git -C "$REPO" add -A
git -C "$REPO" commit -q -m go
SHA=$(git -C "$REPO" rev-parse --short HEAD)
export BRINED_ALMANAC_OP_TOKEN=stub-token
GO_STATE=$TMP/go-state
RUST_STATE=$TMP/rust-state
# go_state [line...]: the Go state dir with these prod.env lines after the skift address, and the
# Rust one holding what its puller writes.
go_state() {
  rm -rf "$GO_STATE" "$RUST_STATE"
  mkdir -p "$GO_STATE" "$RUST_STATE/transcripts" "$RUST_STATE/host-state"
  printf '%s\n' 'SKIFT_ADDRESS=http://skift.invalid' "$@" >"$GO_STATE/prod.env"
  export BRINED_ALMANAC_STATE=$RUST_STATE BRINED_ALMANAC_GO_STATE=$GO_STATE
}

go_state
before=$(find "$RUST_STATE" | sort)
run_deploy --go
check "go: a prod.env with no mode deploys, as a read-only dry run, and says so" "0 1" \
  "$rc $(grep -c 'read-only dry run' "$TMP/out" || true)"
check "go: builds one image, from go.Containerfile, under the sha only" "1 1" \
  "$(called '^docker build') $(called "^docker build -f go.Containerfile -t brined-almanac-go:$SHA \. ")"
check "go: every compose call names its own file and project" "0" \
  "$(grep '^docker compose ' "$LOG" | grep -vc '^docker compose -f compose.go.prod.yaml -p brined-almanac-go-prod ' || true)"
check "go: healthz is asked inside the container, never from the host" "1 0" \
  "$(called '^docker compose .* exec -T almanac curl -fsS http://127.0.0.1:8790/healthz ') $(called '^curl ')"
order=$(sed -n -e 's/^docker compose.* up -d --wait.*/up/p' -e 's/^docker compose.* curl .*healthz.*/healthz/p' -e 's/^docker compose.* sync-check.*/sync-check/p' -e 's/^docker tag .*/tag/p' "$LOG" | tr '\n' ' ')
check "go: up, healthz, sync-check, then the tag" "up healthz sync-check tag " "$order"
check "go: only brined-almanac-go:prod moves" "1 1" "$(called '^docker tag ') $(called "^docker tag brined-almanac-go:$SHA brined-almanac-go:prod ")"
check "go: no collector, puller run or LaunchAgent" "0 0 0" "$(called '^collect ') $(called ' run --rm') $(called '^install-host-state')"
check "go: tiers.toml lands in its own state dir, and Rust's gains nothing" "yes $before" \
  "$([ -s "$GO_STATE/tiers.toml" ] && echo yes) $(find "$RUST_STATE" | sort)"

go_state 'ALMANAC_MODE=live'
run_deploy --go
check "go: a mode copied from Rust's prod.env stays read-only" "0 1" "$rc $(grep -c 'read-only dry run' "$TMP/out" || true)"

# A Go stack nobody switched to has a store that never heard of what Rust filed.
for live in '' rust switching-to-go switching-to-rust; do
  go_state 'ALMANAC_MODE=live' 'ALMANAC_READ_ONLY=0'
  [ -z "$live" ] || echo "$live" >"$RUST_STATE/live-stack"
  run_deploy --go
  check "go live, live-stack [$live]: refused before a build, and names the switch" "1 0 1" "$rc $(called '^docker build') $(grep -c 'scripts/switch --to go' "$TMP/err" || true)"
done
go_state
echo rust >"$RUST_STATE/live-stack"
rm -f "$TMP/lock-at-up"
run_deploy --go
check "go read-only, live-stack [rust]: deploys, with no lock, since it files nothing" "0 free" "$rc $(held_during_up)"

go_state 'ALMANAC_MODE=live' 'ALMANAC_READ_ONLY=0'
echo go >"$RUST_STATE/live-stack"
run_deploy --go
check "go: live needs both settings, and says so" "0 1 0" "$rc $(grep -c 'deploy: LIVE' "$TMP/out" || true) $(grep -c 'read-only dry run' "$TMP/out" || true)"
check "go live: asked whether Rust's almanac runs, before the build and before up" "2" \
  "$(called '^docker ps -q --filter label=com.docker.compose.project=brined-almanac-prod --filter label=com.docker.compose.service=almanac ')"
check "go live: holds the switch lock while up runs, and drops it" "held no" "$(held_during_up) $([ -L "$RUST_STATE/switch.lock" ] && echo yes || echo no)"
ln -s "$(process_id $$)" "$RUST_STATE/switch.lock"
run_deploy --go
check "go live while a switch runs: refused before up" "1 0" "$rc $(called ' up -d')"
rm "$RUST_STATE/switch.lock"
export RUST_RUNNING=1
run_deploy --go
check "go live beside a running Rust almanac: refused before a build" "1 0 1" "$rc $(called '^docker build') $(grep -c 'file everything twice' "$TMP/err" || true)"
run_deploy --go --rollback abc1234
check "go live rollback beside a running Rust almanac: refused before up" "1 0" "$rc $(called ' up -d')"
unset RUST_RUNNING
export PS_FAIL=1
run_deploy --go
check "go live when docker cannot say: refused" "1 0" "$rc $(called '^docker build')"
unset PS_FAIL
export RUST_RUNNING=1
go_state
run_deploy --go
check "go read-only beside a running Rust almanac: deploys" "0" "$rc"
unset RUST_RUNNING

# The build takes minutes, so what prod.env says and whether Rust runs are asked again before up.
go_state
echo go >"$RUST_STATE/live-stack"
export BUILD_ADDS=$'ALMANAC_MODE=live\nALMANAC_READ_ONLY=0'
run_deploy --go
check "go, prod.env goes live during the build: says LIVE after the build" "0 1" \
  "$rc $(sed -n '/^deploy: built/,$p' "$TMP/out" | grep -c 'deploy: LIVE' || true)"
order=$(grep -v '^op ' "$LOG" | grep -B1 ' up -d --wait' | head -n 1 | cut -c1-12)
check "go, prod.env goes live during the build: Rust is asked about right before up" "docker ps -q" "$order"
go_state
export RUST_RUNNING=1
run_deploy --go
check "go, prod.env goes live during the build beside Rust: refused before up" "1 0 0 1" \
  "$rc $(called ' up -d') $(called '^docker tag ') $(grep -c 'file everything twice' "$TMP/err" || true)"
unset RUST_RUNNING
go_state
export BUILD_ADDS='ALMANAC_READ_ONLY=0'
run_deploy --go
check "go, prod.env goes half live during the build: refused before up" "1 0 1" \
  "$rc $(called ' up -d') $(grep -c 'neither read-only' "$TMP/err" || true)"
unset BUILD_ADDS
go_state 'ALMANAC_MODE=live' 'ALMANAC_READ_ONLY=0'
echo go >"$RUST_STATE/live-stack"
export RUST_STARTS=1
run_deploy --go
check "go live, Rust starts during the build: refused before up" "1 1 0" "$rc $(called '^docker build') $(called ' up -d')"
unset RUST_STARTS
rm -f "$TMP/rust-started"

for bad in 'ALMANAC_MODE=Live|ALMANAC_READ_ONLY=0' 'ALMANAC_MODE=dry-run|ALMANAC_READ_ONLY=0' 'ALMANAC_MODE=live|ALMANAC_READ_ONLY=' 'ALMANAC_MODE=live|ALMANAC_READ_ONLY=false'; do
  go_state "${bad%|*}" "${bad#*|}"
  run_deploy --go
  check "go mode [$bad]: refused before docker, op and collect" "1 0 1" "$rc $(acted) $(grep -c 'neither read-only' "$TMP/err" || true)"
done

go_state
printf 'TASKCHAMPION_SYNC_URL=https://tc.invalid\n' >"$GO_STATE/prod.env"
run_deploy --go
check "go address: taskchampion alone is refused, since the image has no task" "1 0 1" "$rc $(acted) $(grep -c 'SKIFT_ADDRESS' "$TMP/err" || true)"
go_state 'TASKCHAMPION_SYNC_URL=https://tc.invalid'
run_deploy --go
check "go address: both are refused, as the daemon does" "1 0" "$rc $(acted)"

go_state
rm "$GO_STATE/prod.env"
run_deploy --go
check "go: no prod.env is refused before docker" "1 0 1" "$rc $(wc -l <"$LOG" | tr -d ' ') $(grep -c "missing in $GO_STATE: prod.env" "$TMP/err" || true)"
go_state
rm -r "$RUST_STATE/transcripts"
run_deploy --go
check "go: no transcripts from the puller is refused before docker, and not created" "1 0 1 no" \
  "$rc $(wc -l <"$LOG" | tr -d ' ') $(grep -c "missing in $RUST_STATE: transcripts" "$TMP/err" || true) $([ -e "$RUST_STATE/transcripts" ] && echo yes || echo no)"
go_state
rmdir "$RUST_STATE/host-state"
run_deploy --go
check "go: no host-state from the puller is refused before docker, and not created" "1 0 1 no" \
  "$rc $(wc -l <"$LOG" | tr -d ' ') $(grep -c "missing in $RUST_STATE: host-state" "$TMP/err" || true) $([ -e "$RUST_STATE/host-state" ] && echo yes || echo no)"

go_state
export BRINED_ALMANAC_GO_STATE=$RUST_STATE
run_deploy --go
check "go: Rust's state dir as its own is refused before docker" "1 0 1" "$rc $(wc -l <"$LOG" | tr -d ' ') $(grep -c "is the Rust stack's state dir" "$TMP/err" || true)"
mkdir "$RUST_STATE/inside"
export BRINED_ALMANAC_GO_STATE=$RUST_STATE/inside
run_deploy --go
check "go: a dir inside Rust's state dir is refused before docker" "1 0" "$rc $(wc -l <"$LOG" | tr -d ' ')"

# Rust's default dir is Rust's too, whatever BRINED_ALMANAC_STATE says, and a symlink hides neither.
go_refused_state() {
  run_deploy --go
  check "go: $1 is refused before docker" "1 0 1" "$rc $(wc -l <"$LOG" | tr -d ' ') $(grep -c "the Go stack needs its own" "$TMP/err" || true)"
}
go_state
cp "$GO_STATE/prod.env" "$PROD_STATE/prod.env"
export BRINED_ALMANAC_GO_STATE=$PROD_STATE
go_refused_state "Rust's default state dir, with BRINED_ALMANAC_STATE set elsewhere"
rm "$PROD_STATE/prod.env"
go_state
mkdir "$RUST_STATE/backups"
ln -s "$RUST_STATE/backups" "$GO_STATE/backups"
go_refused_state "a backups dir that is a symlink to Rust's"
mkdir -p "$PROD_STATE/backups"
ln -sfn "$PROD_STATE/backups" "$GO_STATE/backups"
go_refused_state "a backups dir that is a symlink to the one in Rust's default dir"
mkdir -p "$TMP/disk"
rmdir "$RUST_STATE/backups"
ln -s "$TMP/disk" "$RUST_STATE/backups"
ln -sfn "$TMP/disk" "$GO_STATE/backups"
go_refused_state "a backups dir that Rust's also links to"
go_state
mkdir "$RUST_STATE/backups" "$TMP/go-disk"
ln -s "$TMP/go-disk" "$GO_STATE/backups"
run_deploy --go
check "go: a backups dir linked somewhere of its own deploys" "0" "$rc"

# With no BRINED_ALMANAC_GO_STATE it uses its own default dir, beside Rust's.
go_state
GO_DEFAULT=$HOME/.local/share/brined-almanac-go
mkdir -p "$GO_DEFAULT"
cp "$GO_STATE/prod.env" "$GO_DEFAULT/prod.env"
unset BRINED_ALMANAC_GO_STATE
run_deploy --go
check "go: its default state dir is its own" "0 yes no" \
  "$rc $([ -s "$GO_DEFAULT/tiers.toml" ] && echo yes || echo no) $([ -e "$PROD_STATE/tiers.toml" ] && echo yes || echo no)"
rm -r "$GO_DEFAULT"
go_state

# A build that fails to come up, and the way back.
export PROD_ID=sha256:old IMAGES=$'prod sha256:old\nabc1234 sha256:old\nzzz9999 sha256:other'
for fail in UP_FAIL HEALTHZ_FAIL SYNC_CHECK_FAIL; do
  go_state
  export "$fail=1"
  run_deploy --go
  check "go, $fail: exit 1, no tag moves, and it prints the way back with --go" "1 0 1" \
    "$rc $(called '^docker tag ') $(grep -c -e 'scripts/deploy --go --rollback abc1234' "$TMP/err" || true)"
  unset "$fail"
done
unset PROD_ID IMAGES
go_state
run_deploy --go --rollback abc1234
check "go rollback: no build, up on the old tag, and it alone moves" "0 0 1 1 1" \
  "$rc $(called '^docker build') $(called '^docker compose.* up -d --wait.*\[tag=abc1234\]') $(called '^docker tag ') $(called '^docker tag brined-almanac-go:abc1234 brined-almanac-go:prod')"
export MISSING_IMAGE=brined-almanac-go:abc1234
run_deploy --go --rollback abc1234
check "go rollback: a missing image refuses before up" "1 0" "$rc $(called ' up -d')"
unset MISSING_IMAGE

export DB_ID=db123 PENDING=2
run_deploy --go
check "go pending: asks its own database, and refuses before building" "1 0 1" \
  "$rc $(called '^docker build') $(called 'exec -T db psql -U brined_almanac_go -d brined_almanac_go ')"
export NO_PENDING_TABLE=1 PROD_ID=sha256:old
run_deploy --go
check "go lost store: refuses, and names the Go restore" "1 0 1" \
  "$rc $(called '^docker build') $(grep -c 'scripts/restore lost-volume --go --lost-at <time> <dump>,' "$TMP/err" || true)"
unset PROD_ID
run_deploy --go
check "go pending: a db no daemon has migrated deploys" "0 1" "$rc $(grep -c 'deploy: 0 pending event(s)' "$TMP/out" || true)"
unset DB_ID PENDING NO_PENDING_TABLE

run_deploy --go --db-only
check "go --db-only: starts db alone" "0 1 0" "$rc $(called '^docker compose -f compose.go.prod.yaml -p brined-almanac-go-prod up -d --wait db ') $(called 'sync-check')"

unset BRINED_ALMANAC_OP_TOKEN
run_deploy --go
check "go, no token: av re-execs it with --go" "0 1 1" "$rc $(called '^av inject .*--go') $(called '^docker tag brined-almanac-go')"

# Go throwaways. No port to give, and one state dir for everything.
go_throwaway() {
  export BRINED_ALMANAC_COMPOSE_PROJECT=drill BRINED_ALMANAC_COMPOSE_FILE=compose.go.throwaway.yaml
  while [ "$1" != -- ]; do
    case $1 in
      *=*) export "${1?}" ;;
      *) unset "$1" ;;
    esac
    shift
  done
  shift
  run_deploy --go "$@"
  unset BRINED_ALMANAC_COMPOSE_PROJECT BRINED_ALMANAC_COMPOSE_FILE BRINED_ALMANAC_PORT
  export BRINED_ALMANAC_STATE=$RUST_STATE BRINED_ALMANAC_GO_STATE=$GO_STATE
}
go_state
mkdir "$GO_STATE/transcripts" "$GO_STATE/host-state"
echo '# none' >"$GO_STATE/tiers.toml"
go_throwaway --
check "go throwaway: deploys with no av or op, and moves no tag" "0 0 0 0" "$rc $(called '^av ') $(called '^op ') $(called '^docker tag ')"
check "go throwaway: every compose call names its file and project" "0" \
  "$(grep '^docker compose ' "$LOG" | grep -vc '^docker compose -f compose.go.throwaway.yaml -p drill ' || true)"
go_throwaway -- --rollback drill-old
check "go throwaway --rollback: up on the old tag" "0 1" "$rc $(called '^docker compose .* -p drill up -d --wait.*\[tag=drill-old\]')"

mkdir -p "$HOME/.local/share/brined-almanac-go"
go_refused() {
  local name=$1 says=$2
  shift 2
  go_throwaway "$@"
  check "go throwaway refused: $name" "1 0 1" "$rc $(wc -l <"$LOG" | tr -d ' ') $(grep -c -- "$says" "$TMP/err" || true)"
}
go_refused "Go prod's project" "is prod's project" BRINED_ALMANAC_COMPOSE_PROJECT=brined-almanac-go-prod --
go_refused "Rust prod's project" "is prod's project" BRINED_ALMANAC_COMPOSE_PROJECT=brined-almanac-prod --
go_refused "Go prod's compose file" "is compose.go.prod.yaml" BRINED_ALMANAC_COMPOSE_FILE=compose.go.prod.yaml --
go_refused "Go prod's state dir" "is prod's state dir" "BRINED_ALMANAC_GO_STATE=$HOME/.local/share/brined-almanac-go" --
go_refused "Rust prod's state dir" "is prod's state dir" "BRINED_ALMANAC_GO_STATE=$PROD_STATE" --
go_refused "no state dir" "would use prod's state dir" BRINED_ALMANAC_GO_STATE --
go_refused "a port" "publishes no port" BRINED_ALMANAC_PORT=18788 --

# And a Rust throwaway cannot be aimed at the Go stack.
throwaway_state
unset BRINED_ALMANAC_GO_STATE
refused "Go prod's project" "is prod's project" BRINED_ALMANAC_COMPOSE_PROJECT=brined-almanac-go-prod --
refused "Go prod's compose file" "is compose.go.prod.yaml" BRINED_ALMANAC_COMPOSE_FILE=compose.go.prod.yaml --
refused "Go prod's state dir" "is prod's state dir" "BRINED_ALMANAC_STATE=$HOME/.local/share/brined-almanac-go" --

# Every runbook section that any run above pointed at is a heading there.
sections=$(grep -oE 'docs/runbooks/[a-z-]+\.md, section [A-Za-z ]+' "$TMP/all-said" | sort -u)
while IFS= read -r section; do
  check "exists: $section" "1" "$(grep -cE "^##+ ${section#*, section }\$" "$here/../${section%%,*}" || true)"
done <<<"$sections"
check "sections: the Go failures name theirs" "Deploy to a throwaway project|Rollback|Switch|When it breaks" \
  "$(sed -n 's/.*go-prod.md, section //p' <<<"$sections" | paste -sd '|' -)"

[ "$fails" -eq 0 ] || exit 1
