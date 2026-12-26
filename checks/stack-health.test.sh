#!/usr/bin/env bash
set -euo pipefail

# Runs checks/stack-health once per scenario against a fake docker on PATH.
# The fake prints $TMP/ps.txt for the Rust project and $TMP/go.txt for the Go one, answers which Go
# almanac files for real from $TMP/go-runs (none, read-only or live), records its
# arguments in $TMP/docker.args, and fails with a daemon error when $TMP/fail exists. The state dir,
# which holds the live-stack file scripts/switch writes, is $TMP/state.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/nodocker" "$TMP/state"

cat >"$TMP/bin/docker" <<'FAKE'
#!/usr/bin/env bash
case "$*" in "ps -q "* | "inspect "*) ;; *) printf '%s\n' "$*" >"$TMP/docker.args" ;; esac
if [ -e "$TMP/fail" ]; then
  echo "Cannot connect to the Docker daemon"
  exit 1
fi
runs=$(cat "$TMP/go-runs" 2>/dev/null || echo none)
case "$*" in
  "ps -q "*project=brined-almanac-go-prod*) [ "$runs" = none ] || echo go123 ;;
  "inspect "*" go123") [ "$runs" != live ] || echo xx ;;
  *project=brined-almanac-go-prod*) cat "$TMP/go.txt" ;;
  *) cat "$TMP/ps.txt" ;;
esac
FAKE
chmod +x "$TMP/bin/docker"

bash_bin=$(command -v bash)
export TMP BRINED_ALMANAC_STATE=$TMP/state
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
  out=$("$here/stack-health" 2>&1) || rc=$?
}

# svc <service> <state> <status>
svc() { printf '%s\t%s\t%s\n' "$1" "$2" "$3"; }
healthy=$(svc db running "Up 3 hours (healthy)"; svc almanac running "Up 3 hours (healthy)"; svc puller running "Up 3 hours (healthy)"; svc backup running "Up 3 hours (healthy)")
without() { printf '%s\n' "$healthy" | grep -v "^$1"$'\t'; }

printf '%s\n' "$healthy" >"$TMP/ps.txt"
run_check
check "all healthy" "0 STACK OK - 4 services healthy" "$rc $out"

{ without puller; svc puller running "Up 3 hours (unhealthy)"; } >"$TMP/ps.txt"
run_check
check "one unhealthy" "2 STACK CRITICAL - puller unhealthy" "$rc $out"

{ without backup; svc backup exited "Exited (1) 2 hours ago"; } >"$TMP/ps.txt"
run_check
check "one exited" "2 STACK CRITICAL - backup exited" "$rc $out"

without db >"$TMP/ps.txt"
run_check
check "one missing" "2 STACK CRITICAL - db missing" "$rc $out"

{ without puller | grep -v "^backup"$'\t'; svc backup exited "Exited (1) 2 hours ago"; svc puller running "Up 3 hours (unhealthy)"; } >"$TMP/ps.txt"
run_check
check "two bad" "2 STACK CRITICAL - puller unhealthy, backup exited" "$rc $out"

{ without almanac; svc almanac running "Up 5 seconds (health: starting)"; } >"$TMP/ps.txt"
run_check
check "still starting" "0 STACK OK - 4 services healthy" "$rc $out"

{ without db; svc db running "Up 3 hours"; } >"$TMP/ps.txt"
run_check
check "no health reported" "0 STACK OK - 4 services healthy" "$rc $out"

args=$(cat "$TMP/docker.args")
oneoff=no
[[ " $args " == *" --filter label=com.docker.compose.oneoff=False "* ]] && oneoff=yes
check "skips one-off containers" "yes" "$oneoff"

check "the right project" "ps -a --filter label=com.docker.compose.project=brined-almanac-prod --filter label=com.docker.compose.oneoff=False --format {{.Label \"com.docker.compose.service\"}}"$'\t'"{{.State}}"$'\t'"{{.Status}}" "$(cat "$TMP/docker.args")"

# Before the cutover, and after a switch back.
printf '%s\n' "$healthy" >"$TMP/ps.txt"
echo read-only >"$TMP/go-runs"
run_check
check "a read-only Go almanac beside a live Rust one is fine" "0 STACK OK - 4 services healthy" "$rc $out"
echo live >"$TMP/go-runs"
for file in none rust; do
  [ $file = none ] || printf 'rust 20261228t010203z\n' >"$TMP/state/live-stack"
  run_check
  check "a live Go almanac beside a live Rust one, live-stack [$file]: critical, since each files what the other files" \
    "2 STACK CRITICAL - go almanac running live beside rust" "$rc $out"
done
rm "$TMP/go-runs" "$TMP/state/live-stack"

# After the cutover. Go files, and Rust keeps only its puller, which fills what Go reads.
go_healthy=$(svc db running "Up 3 hours (healthy)"; svc almanac running "Up 3 hours (healthy)"; svc backup running "Up 3 hours (healthy)")
go_without() { printf '%s\n' "$go_healthy" | grep -v "^$1"$'\t'; }
{ without almanac; svc almanac exited "Exited (0) 2 hours ago"; } >"$TMP/ps.txt"
printf '%s\n' "$go_healthy" >"$TMP/go.txt"
printf 'rust\n' >"$TMP/state/live-stack"
run_check
check "rust is meant to be live, and is down: critical, whatever Go does" "2 STACK CRITICAL - almanac exited" "$rc $out"
printf 'go 20261228t010203z\n' >"$TMP/state/live-stack"
run_check
check "go is live, and Rust's almanac is stopped on purpose" "0 STACK OK - 4 services healthy" "$rc $out"

svc puller running "Up 3 hours (healthy)" >"$TMP/ps.txt"
run_check
check "go is live, and nothing of Rust's but the puller exists" "0 STACK OK - 4 services healthy" "$rc $out"

{ go_without almanac; svc almanac exited "Exited (1) 2 minutes ago"; } >"$TMP/go.txt"
run_check
check "go is live and down" "2 STACK CRITICAL - go almanac exited" "$rc $out"

: >"$TMP/go.txt"
run_check
check "go is live and gone" "2 STACK CRITICAL - go db missing, go almanac missing, go backup missing" "$rc $out"

printf '%s\n' "$go_healthy" >"$TMP/go.txt"
svc puller running "Up 3 hours (unhealthy)" >"$TMP/ps.txt"
run_check
check "go is live, and Rust's puller is unhealthy" "2 STACK CRITICAL - puller unhealthy" "$rc $out"

without puller >"$TMP/ps.txt"
run_check
check "both almanacs run: critical, since each files what the other files" \
  "2 STACK CRITICAL - puller missing, almanac running beside go" "$rc $out"

svc puller running "Up 3 hours (healthy)" >"$TMP/ps.txt"
: >"$TMP/go.txt"
printf 'switching-to-go 20261228t010203z\n' >"$TMP/state/live-stack"
run_check
check "mid-switch: both almanacs are down on purpose" "0 STACK OK - switching-to-go, puller healthy" "$rc $out"

: >"$TMP/ps.txt"
run_check
check "mid-switch: the puller still counts" "2 STACK CRITICAL - puller missing" "$rc $out"

svc puller running "Up 3 hours (healthy)" >"$TMP/ps.txt"
touch -t 202601010000 "$TMP/state/live-stack"
run_check
check "a switch left unfinished: critical, since nothing files" "2 STACK CRITICAL - switching-to-go for over 30 minutes, and nothing files until it is finished" "$rc $out"

printf 'golang\n' >"$TMP/state/live-stack"
run_check
check "a live-stack file nobody wrote: unknown, not ok" "3 STACK UNKNOWN - live-stack is neither rust, go nor switching" "$rc $out"
: >"$TMP/state/live-stack"
run_check
check "an empty live-stack file: unknown, not rust" "3 STACK UNKNOWN - live-stack is neither rust, go nor switching" "$rc $out"
rm "$TMP/state/live-stack"

touch "$TMP/fail"
run_check
check "docker fails" "3 STACK UNKNOWN - docker not reachable" "$rc $out"
rm -f "$TMP/fail"

rc=0
out=$(
  export PATH="$TMP/nodocker"
  "$bash_bin" "$here/stack-health" 2>&1
) || rc=$?
check "docker absent" "3 STACK UNKNOWN - docker not found" "$rc $out"

if [ "$fails" -ne 0 ]; then
  echo "$fails case(s) failed" >&2
  exit 1
fi
