#!/usr/bin/env bash
set -euo pipefail

# Runs a copy of scripts/mill-tick in a temp checkout with stub budget-check, github-app-token,
# mill and skift, and fixture tiers.toml files. The stubs record what they were called
# with, so each case checks the decision and also what reached argv, the environment and the logs.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$here/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

R=$TMP/repo
mkdir -p "$R/scripts" "$TMP/bin"
cp "$here/mill-tick" "$R/scripts/mill-tick"
cp "$repo_root/budget.toml" "$R/budget.toml"
TOKEN=ghs_stubtokenvalue123
export ALMANAC_MILL_LOG_DIR=$TMP/log ALMANAC_BUDGET_TRANSCRIPTS=$TMP/transcripts
mkdir -p "$ALMANAC_BUDGET_TRANSCRIPTS"

cat >"$R/scripts/budget-check" <<STUB
#!/usr/bin/env bash
echo "budget-check \$*" >>"$TMP/calls"
if [ -e "$TMP/budget-rc" ]; then echo "boom" >&2; exit "\$(cat "$TMP/budget-rc")"; fi
if [ -e "$TMP/budget-garbage" ]; then echo "not json"; exit 0; fi
if [ -e "$TMP/budget-skip" ]; then
  echo '{"decision":"skip","window":"07-24","idle_minutes_required":30,"idle_minutes":2,"reason":"a transcript was written 2m ago"}'
else
  echo '{"decision":"run","window":"07-24","idle_minutes_required":30,"idle_minutes":90,"reason":"idle 90m"}'
fi
STUB
cat >"$R/scripts/github-app-token" <<STUB
#!/usr/bin/env bash
echo "github-app-token \$*" >>"$TMP/calls"
if [ -e "$TMP/mint-fails" ]; then echo "HTTP 401: Bad credentials" >&2; exit 1; fi
echo $TOKEN
STUB
cat >"$TMP/bin/mill" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" >"$TMP/worker-argv"
env >"$TMP/worker-env"
file=\$CREDENTIALS_DIRECTORY/forge-token
{ stat -c %a "\$file" 2>/dev/null || stat -f %Lp "\$file"; stat -c %a "\$CREDENTIALS_DIRECTORY" 2>/dev/null || stat -f %Lp "\$CREDENTIALS_DIRECTORY"; cat "\$file"; } >"$TMP/worker-token"
echo "\$file" >"$TMP/worker-file"
if [ -e "$TMP/worker-sleeps" ]; then echo started >"$TMP/worker-started"; exec sleep 30; fi
exit "\$(cat "$TMP/worker-rc" 2>/dev/null || echo 0)"
STUB
cat >"$TMP/bin/skift" <<STUB
#!/usr/bin/env bash
echo "skift \$*" >>"$TMP/skift-calls"
[ "\$1 \$2" = "node list" ] || { echo "skift stub: not a read: \$*" >&2; exit 9; }
[ ! -e "$TMP/skift-fails" ] || { echo '{"code":"unavailable"}' >&2; exit 1; }
case " \$* " in
  *" --held "*) jq -c '{nodes: .}' "$TMP/held.json" ;;
  *" --page-token "*) jq -c '{nodes: .}' "$TMP/page2.json" ;;
  *) if [ -e "$TMP/page2.json" ]; then jq -c '{nodes: ., next_page_token: "p2"}' "$TMP/page1.json"
     else jq -c '{nodes: .}' "$TMP/page1.json"; fi ;;
esac
STUB
chmod +x "$R/scripts"/* "$TMP/bin"/*
export PATH="$TMP/bin:$PATH"
tick="$R/scripts/mill-tick"

fails=0
check() {
  local name=$1 want=$2 got=$3
  if [ "$want" = "$got" ]; then echo "ok   $name"; else echo "FAIL $name: want [$want] got [$got]"; fails=$((fails + 1)); fi
}
has() { # has NAME FILE PATTERN: the file contains the fixed string
  if grep -qF -- "$3" "$2"; then echo "ok   $1"; else echo "FAIL $1: [$3] not in $2:"; sed 's/^/     /' "$2"; fails=$((fails + 1)); fi
}
lacks() {
  if grep -qF -- "$3" "$2"; then echo "FAIL $1: [$3] found in $2"; fails=$((fails + 1)); else echo "ok   $1"; fi
}

reset() {
  rm -rf "$TMP/log" "$TMP"/calls "$TMP"/skift-calls "$TMP"/worker-* "$TMP"/budget-* "$TMP"/mint-fails \
    "$TMP"/skift-fails "$TMP"/page2.json "$TMP"/held.json "$TMP"/started
  echo '[]' >"$TMP/held.json"
  echo '[]' >"$TMP/page1.json"
  : >"$TMP/calls"
  cat >"$R/tiers.toml" <<'TOML'
[[repo]]
name = "technicalpickles/alpha"
tiers = ["active"]
fair_game = ["mill"]
untrusted_input = ["mill"]

[[repo]]
name = "technicalpickles/beta"
tiers = ["active"]
fair_game = ["mill"]

[[repo]]
name = "technicalpickles/gamma"
tiers = ["active"]
TOML
  rm -f "$R/local/tiers.toml"
}

# node N REPO READY LABELS...: a security-alerts finding, with a ULID-shaped id that sorts by N.
node() {
  local n=$1 repo=$2 ready=$3 labels
  shift 3
  labels=$(printf '%s\n' almanac "$@" | jq -R . | jq -sc .)
  jq -nc --arg id "$(printf '01M9%022d' "$n")" --arg ref "${repo##*/}#$n" --arg title "security-alerts: 2 overdue on $repo (2 high)" \
    --argjson ready "$ready" --argjson labels "$labels" \
    '{id: $id, number: "1", title: $title, status: "open", labels: $labels, ready: $ready, reference: $ref}'
}
nodes() { jq -sc . >"$TMP/page1.json"; }

go() { rc=0; "$tick" "$@" >"$TMP/out" 2>"$TMP/err" || rc=$?; }
logline() { tail -1 "$ALMANAC_MILL_LOG_DIR/ticks.jsonl"; }

# The committed tiers.toml declares no repository fair game, and parses.
check "committed-declares-no-fair-game" "0" "$(grep -c '^[[:space:]]*fair_game' "$repo_root/tiers.toml" || true)"

# --- budget -------------------------------------------------------------------------------------
reset
touch "$TMP/budget-skip"
node 1 technicalpickles/alpha true | nodes
go --run
check "budget-skip-exits-clean" "0" "$rc"
has "budget-skip-says-why" "$TMP/out" "a transcript was written 2m ago"
check "budget-skip-never-reads-skift" "no" "$([ -e "$TMP/skift-calls" ] && echo yes || echo no)"
check "budget-skip-never-mints" "0" "$(grep -c github-app-token "$TMP/calls" || true)"
check "budget-skip-is-logged" "skip" "$(logline | jq -r .decision)"

reset
echo 2 >"$TMP/budget-rc"
go --run
check "budget-error-is-no-run" "1" "$rc"
check "budget-error-never-reads-skift" "no" "$([ -e "$TMP/skift-calls" ] && echo yes || echo no)"

reset
touch "$TMP/budget-garbage"
go --run
check "budget-garbage-is-no-run" "1" "$rc"

# --- refusals -----------------------------------------------------------------------------------
reset
{ node 1 technicalpickles/gamma true; } | nodes
go
check "undeclared-repo-exits-clean" "0" "$rc"
has "undeclared-repo-refused" "$TMP/out" "refused  technicalpickles/gamma gamma#1: not declared fair game for mill in tiers.toml"
has "nothing-to-take" "$TMP/out" "decision: nothing to take"

reset
{ node 1 technicalpickles/unlisted true; } | nodes
go
has "repo-absent-from-tiers-refused" "$TMP/out" "not declared fair game"

reset
{ node 1 technicalpickles/beta true mine; } | nodes
go
has "mine-refused" "$TMP/out" "refused  technicalpickles/beta beta#1: labelled mine"

reset
{ node 1 technicalpickles/beta true untrusted-input; } | nodes
go
has "untrusted-label-refused" "$TMP/out" "untrusted input: the node carries the untrusted-input label"

reset
{ node 1 technicalpickles/beta true; } | nodes
go
has "unlabelled-finding-still-untrusted" "$TMP/out" "from before the label existed"
check "unlabelled-finding-not-taken" "0" "$(grep -c '^decision: take' "$TMP/out" || true)"

reset
{ node 1 technicalpickles/alpha false; } | nodes
go
has "unready-refused" "$TMP/out" "not ready: leased or blocked"

reset
{ node 1 technicalpickles/alpha false; } | nodes
jq -nc '[{reference: "alpha#1"}]' >"$TMP/held.json"
go
has "held-refused" "$TMP/out" "alpha#1: held"

reset
{ node 1 technicalpickles/alpha false; node 2 technicalpickles/alpha true; } | nodes
go
has "leased-older-finding-means-in-flight" "$TMP/out" "may be in flight"

reset
{ node 1 technicalpickles/alpha true; node 2 technicalpickles/alpha false; } | nodes
go
has "newest-finding-leased-refuses-repo-not-older" "$TMP/out" "alpha#2: not ready"
lacks "older-finding-not-offered" "$TMP/out" "decision: take"

reset
{ node 1 technicalpickles/alpha true; node 2 technicalpickles/alpha true mine; } | nodes
go
has "newest-mine-refuses-repo-not-older" "$TMP/out" "alpha#2: labelled mine"

reset
{ node 1 technicalpickles/alpha true; } | nodes
cat >>"$R/tiers.toml" <<'TOML'
[[repo]]
name = "otherowner/delta"
tiers = ["active"]
fair_game = ["mill"]
TOML
{ node 1 technicalpickles/alpha true; node 3 otherowner/delta true; } | nodes
go
has "other-owner-refused" "$TMP/out" "installed for technicalpickles only"

# Titles and names are data: only the exact almanac title shape counts, and nothing runs.
reset
{
  jq -nc '{id: "01M9000000000000000000000X", title: "security-alerts: 1 overdue on technicalpickles/$(touch PWNED) (1 high)", status: "open", labels: ["almanac"], ready: true, reference: "alpha#9"}'
  jq -nc '{id: "01M9000000000000000000000Y", title: "security-alerts: 1 overdue on technicalpickles/alpha (1 high); rm -rf", status: "open", labels: ["almanac"], ready: true, reference: "alpha#8"}'
  jq -nc '{id: "01M9000000000000000000000Z", title: "security-alerts: 1 overdue on technicalpickles/alpha (1 high)", status: "open", labels: ["almanac"], ready: true, reference: "alpha#1; touch PWNED"}'
  jq -nc '{id: "lowercase-not-a-ulid", title: "security-alerts: 1 overdue on technicalpickles/alpha (1 high)", status: "open", labels: ["almanac"], ready: true, reference: "alpha#7"}'
  jq -nc '{id: "01M9000000000000000000000W", title: "security-alerts: 1 overdue on technicalpickles/alpha (1 high)", status: "open", labels: ["other"], ready: true, reference: "alpha#6"}'
} | nodes
go --run
check "hostile-titles-exit-clean" "0" "$rc"
check "hostile-titles-nothing-considered" "0" "$(grep -cE '^(eligible|refused)' "$TMP/out" || true)"
check "hostile-titles-run-nothing" "no" "$([ -e "$tick/../../PWNED" ] || [ -e PWNED ] && echo yes || echo no)"
check "hostile-titles-never-mint" "0" "$(grep -c github-app-token "$TMP/calls" || true)"

# --- local tiers and config errors --------------------------------------------------------------
reset
mkdir -p "$R/local"
cat >"$R/local/tiers.toml" <<'TOML'
[[repo]]
name = "technicalpickles/zeta"
tiers = ["active"]
fair_game = ["mill"]
untrusted_input = ["mill"]
TOML
{ node 4 technicalpickles/zeta true; } | nodes
go
has "local-tiers-are-read" "$TMP/out" "decision: take zeta#4 in technicalpickles/zeta"

for bad in 'fair_game = ["Mill"]' 'untrusted_input = ["mill"]' 'fair_game = "mill"' 'fair_gme = ["mill"]'; do
  reset
  printf '[[repo]]\nname = "technicalpickles/alpha"\ntiers = ["active"]\n%s\n' "$bad" >"$R/tiers.toml"
  { node 1 technicalpickles/alpha true; } | nodes
  go --run
  check "bad-tiers-no-run [$bad]" "1" "$rc"
  check "bad-tiers-never-mint [$bad]" "0" "$(grep -c github-app-token "$TMP/calls" || true)"
done

reset
touch "$TMP/skift-fails"
go --run
check "skift-error-is-no-run" "1" "$rc"
check "skift-error-never-mints" "0" "$(grep -c github-app-token "$TMP/calls" || true)"

# --- the decision ---------------------------------------------------------------------------------
reset
{ node 1 technicalpickles/alpha true untrusted-input; node 5 technicalpickles/beta true; node 7 technicalpickles/alpha true untrusted-input; } | nodes
go
check "dry-run-exits-clean" "0" "$rc"
has "dry-run-takes-newest-of-the-opted-in-repo" "$TMP/out" "decision: take alpha#7 in technicalpickles/alpha"
has "dry-run-notes-superseded" "$TMP/out" "1 older finding(s) superseded"
has "dry-run-prints-the-command" "$TMP/out" "mill run alpha#7 --workflow dependency-alerts --origin https://github.com/technicalpickles/alpha.git --no-ask"
check "dry-run-mints-nothing" "0" "$(grep -c github-app-token "$TMP/calls" || true)"
check "dry-run-starts-no-worker" "no" "$([ -e "$TMP/worker-argv" ] && echo yes || echo no)"
check "dry-run-creates-no-token-dir" "0" "$(find "$ALMANAC_MILL_LOG_DIR/run" -name 'tick-*' 2>/dev/null | wc -l | tr -d ' ')"
check "dry-run-is-logged" "dry-run take alpha#7" "$(logline | jq -r '"\(.mode) \(.decision) \(.node)"')"
check "skift-reads-only" "0" "$(grep -vc '^skift node list ' "$TMP/skift-calls" || true)"

reset
{ node 3 technicalpickles/alpha true; } | nodes
node 9 technicalpickles/alpha true >"$TMP/p2.one"
jq -sc . "$TMP/p2.one" >"$TMP/page2.json"
go
has "second-page-is-read" "$TMP/out" "decision: take alpha#9 in technicalpickles/alpha"

reset
{ node 3 technicalpickles/alpha true; node 8 technicalpickles/beta true; } | nodes
go
has "untrusted-opt-in-gates-per-repo" "$TMP/out" "refused  technicalpickles/beta beta#8: untrusted input"
has "opted-in-repo-taken" "$TMP/out" "decision: take alpha#3 in technicalpickles/alpha"

# --- --run ----------------------------------------------------------------------------------------
reset
{ node 3 technicalpickles/alpha true; } | nodes
go --run
check "run-exits-0" "0" "$rc"
check "run-mints-for-the-repo-name-only" "github-app-token alpha" "$(grep github-app-token "$TMP/calls")"
check "mill-argv-is-stock-flags-only" "run alpha#3 --workflow dependency-alerts --origin https://github.com/technicalpickles/alpha.git --no-ask" \
  "$(paste -sd' ' "$TMP/worker-argv")"
check "mill-reads-the-token-from-the-credentials-dir" "$TMP/log/run/tick-" "$(sed 's/tick-.*/tick-/' "$TMP/worker-file")"
check "token-file-is-0600-in-a-0700-dir-with-the-token" "600 700 $TOKEN" "$(paste -sd' ' "$TMP/worker-token")"
check "token-file-removed-after-run" "no" "$([ -e "$(cat "$TMP/worker-file")" ] && echo yes || echo no)"
check "token-dir-removed-after-run" "no" "$([ -e "$(dirname "$(cat "$TMP/worker-file")")" ] && echo yes || echo no)"
lacks "token-not-in-mill-argv" "$TMP/worker-argv" "$TOKEN"
lacks "token-not-in-mill-env" "$TMP/worker-env" "$TOKEN"
lacks "token-not-on-stdout" "$TMP/out" "$TOKEN"
lacks "token-not-on-stderr" "$TMP/err" "$TOKEN"
lacks "token-not-in-log" "$ALMANAC_MILL_LOG_DIR/ticks.jsonl" "$TOKEN"
check "run-logs-decision-and-outcome" "take ok" "$(jq -rs '"\(.[0].decision) \(.[1].outcome)"' "$ALMANAC_MILL_LOG_DIR/ticks.jsonl")"

reset
{ node 3 technicalpickles/alpha true; } | nodes
GH_TOKEN=ambient-gh MILL_FORGE_TOKEN=ambient-forge OP_SERVICE_ACCOUNT_TOKEN=ambient-op go --run
lacks "ambient-credentials-stay-out-of-worker-env-gh" "$TMP/worker-env" "ambient-gh"
lacks "ambient-credentials-stay-out-of-worker-env-op" "$TMP/worker-env" "ambient-op"
lacks "ambient-credentials-stay-out-of-worker-env-forge" "$TMP/worker-env" "ambient-forge"

reset
{ node 3 technicalpickles/alpha true; } | nodes
echo 3 >"$TMP/worker-rc"
go --run
check "worker-failure-fails-the-tick" "1" "$rc"
check "worker-failure-still-removes-token" "no" "$([ -e "$(cat "$TMP/worker-file")" ] && echo yes || echo no)"
check "worker-failure-is-logged" "mill exited 3" "$(logline | jq -r .outcome)"

reset
{ node 3 technicalpickles/alpha true; } | nodes
touch "$TMP/mint-fails"
go --run
check "mint-failure-fails-the-tick" "1" "$rc"
has "mint-failure-says-why" "$TMP/err" "Bad credentials"
check "mint-failure-starts-no-worker" "no" "$([ -e "$TMP/worker-argv" ] && echo yes || echo no)"
check "mint-failure-leaves-no-token-dir" "0" "$(find "$ALMANAC_MILL_LOG_DIR/run" -name 'tick-*' | wc -l | tr -d ' ')"

reset
{ node 3 technicalpickles/alpha true; } | nodes
mkdir -p "$TMP/bin-no-mill"
ln -sf "$TMP/bin/skift" "$TMP/bin-no-mill/skift"
PATH="$TMP/bin-no-mill:${PATH#"$TMP/bin:"}" go --run
check "no-mill-on-path-is-no-run" "1" "$rc"
has "no-mill-on-path-says-so" "$TMP/err" "mill is not on PATH"
check "no-mill-on-path-mints-nothing" "0" "$(grep -c github-app-token "$TMP/calls" || true)"

# SIGTERM mid-run still removes the token.
reset
{ node 3 technicalpickles/alpha true; } | nodes
touch "$TMP/worker-sleeps"
"$tick" --run >"$TMP/out" 2>"$TMP/err" &
pid=$!
for _ in $(seq 100); do [ -e "$TMP/worker-started" ] && break; sleep 0.1; done
kill -TERM "$pid"
rc=0
wait "$pid" || rc=$?
check "sigterm-ends-the-tick" "143" "$rc"
check "sigterm-removes-token-dir" "0" "$(find "$ALMANAC_MILL_LOG_DIR/run" -name 'tick-*' | wc -l | tr -d ' ')"
rm -f "$TMP/worker-sleeps"

# A tick killed outright leaves a token dir; the next one sweeps it.
reset
{ node 3 technicalpickles/alpha true; } | nodes
mkdir -p "$ALMANAC_MILL_LOG_DIR/run/tick-leftover"
chmod 700 "$ALMANAC_MILL_LOG_DIR" "$ALMANAC_MILL_LOG_DIR/run"
echo old >"$ALMANAC_MILL_LOG_DIR/run/tick-leftover/forge-token"
go --run
check "next-tick-sweeps-a-killed-ticks-token" "no" "$([ -e "$ALMANAC_MILL_LOG_DIR/run/tick-leftover" ] && echo yes || echo no)"

# One tick at a time.
reset
{ node 3 technicalpickles/alpha true; } | nodes
mkdir -p "$ALMANAC_MILL_LOG_DIR/run"
chmod 700 "$ALMANAC_MILL_LOG_DIR" "$ALMANAC_MILL_LOG_DIR/run"
python3 -c 'import fcntl,sys,time
f=open(sys.argv[1],"w"); fcntl.flock(f,fcntl.LOCK_EX); print("held",flush=True); time.sleep(20)' "$ALMANAC_MILL_LOG_DIR/run/lock" >"$TMP/lockheld" &
holder=$!
for _ in $(seq 100); do [ -s "$TMP/lockheld" ] && break; sleep 0.1; done
go --run
kill "$holder" 2>/dev/null || true
check "locked-tick-exits-clean" "0" "$rc"
has "locked-tick-says-so" "$TMP/out" "another tick holds the lock"
check "locked-tick-mints-nothing" "0" "$(grep -c github-app-token "$TMP/calls" || true)"

# The run directory must be private.
reset
mkdir -p "$ALMANAC_MILL_LOG_DIR"
chmod 755 "$ALMANAC_MILL_LOG_DIR"
go --run
check "open-log-dir-is-refused" "1" "$rc"
chmod 700 "$ALMANAC_MILL_LOG_DIR"

if [ "$fails" -ne 0 ]; then echo "$fails failed"; exit 1; fi
