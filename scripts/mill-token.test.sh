#!/usr/bin/env bash
# shellcheck disable=SC2016 # wait_for evals its argument
set -euo pipefail

# Runs scripts/mill-token with the real github-app-token and openssl, a throwaway key, stubs for op,
# curl and systemd-notify, and a clock that each stubbed sleep moves. scripts/mill-vm-bootstrap
# --drill runs the same script in its real unit, in the VM.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
pid=''
trap '[ -z "$pid" ] || kill "$pid" 2>/dev/null || true; rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin"
openssl genrsa -out "$TMP/key.pem" 2048 2>/dev/null
echo stub-service-account-token >"$TMP/op-token"
real_sleep=$(command -v sleep)

cat >"$TMP/bin/op" <<STUB
#!/usr/bin/env bash
printf 'op %s\n' "\$*" >>"$TMP/argv"
[ ! -e "$TMP/op-broken" ] && [ "\${OP_SERVICE_ACCOUNT_TOKEN:-}" = stub-service-account-token ] || exit 1
case "\$*" in
  "read op://mill-runner/github-app/client-id") echo Iv1.stub ;;
  "read op://mill-runner/github-app/private-key.pem") cat "$TMP/key.pem" ;;
  *) exit 1 ;;
esac
STUB
cat >"$TMP/bin/curl" <<STUB
#!/usr/bin/env bash
printf 'curl %s\n' "\$*" >>"$TMP/argv"
header=\$(cat)
case "\$*" in
  *"https://api.github.com/app") printf '{"slug":"stub-app","permissions":{"metadata":"read","contents":"write"}}\n%s' "\$(cat "$TMP/app-code")" ;;
  *"https://api.github.com/app/installations") printf '%s\n200' "\$(cat "$TMP/installations")" ;;
  *"/users/technicalpickles/installation") printf '{"id":7}\n200' ;;
  *"/app/installations/7/access_tokens")
    while [ "\$1" != -d ]; do shift; done
    printf '%s\n' "\$2" >>"$TMP/bodies"
    printf '{"token":"ghs_stub%s"}\n201' "\$(wc -l <"$TMP/bodies" | tr -d ' ')" ;;
  *"-X DELETE"*"/installation/token") echo "\${header##* }" >>"$TMP/revoked"; [ ! -e "$TMP/github-down" ] ;;
  *) exit 1 ;;
esac
STUB
cat >"$TMP/bin/systemd-notify" <<STUB
#!/usr/bin/env bash
echo "\$* \$(cat "$TMP/run/forge-token")" >>"$TMP/ready"
STUB
# One stubbed sleep is worth the seconds asked for, and waits for the test to allow it. Each start has
# a clock of its own, because a stopped script leaves its sleep behind, and that can still move a clock.
cat >"$TMP/bin/sleep" <<STUB
#!/usr/bin/env bash
until [ "\$(cat "\$CLOCK/now")" -lt "\$(cat "\$CLOCK/until")" ]; do $real_sleep 0.02; done
echo \$((\$(cat "\$CLOCK/now") + \$1)) >"\$CLOCK/now.new" && mv "\$CLOCK/now.new" "\$CLOCK/now"
STUB
printf '#!/usr/bin/env bash\ncat "$CLOCK/now"\n' >"$TMP/bin/date"
# Says how long it was given, and with mint-hangs there, gives up as a real one would at the limit.
cat >"$TMP/bin/timeout" <<STUB
#!/usr/bin/env bash
echo "timeout \$1" >>"$TMP/limits"
[ ! -e "$TMP/mint-hangs" ] || exit 124
shift
exec "\$@"
STUB
chmod +x "$TMP/bin"/*
export PATH="$TMP/bin:$PATH"

fails=0
check() {
  if [ "$2" = "$3" ]; then echo "ok   $1"; else
    echo "FAIL $1: want [$2] got [$3]"
    fails=$((fails + 1))
  fi
}
lines() { if [ -e "$1" ]; then wc -l <"$1" | tr -d ' '; else echo 0; fi; }
wait_for() { for _ in $(seq 1 500); do if eval "$1"; then return 0; fi; "$real_sleep" 0.02; done; return 1; }

# start [op-broken]: run the script for one repository, with the clock stopped at 0 minutes.
start() {
  rm -rf "$TMP"/{run,argv,bodies,revoked,ready,op-broken,github-down,limits,mint-hangs}
  mkdir "$TMP/run"
  [ $# -eq 0 ] || touch "$TMP/$1"
  export CLOCK
  CLOCK=$(mktemp -d "$TMP/clock.XXXXXX")
  echo 1000000 | tee "$CLOCK/now" >"$CLOCK/until"
  (umask 027 && OP_TOKEN_FILE="$TMP/op-token" RUNTIME_DIRECTORY="$TMP/run" exec "$here/mill-token" sb) \
    >"$TMP/out" 2>&1 &
  pid=$!
}
# minutes <n>: let the clock run to n minutes, and the script get through what happens by then.
minutes() {
  echo $((1000000 + $1 * 60)) >"$CLOCK/until.new" && mv "$CLOCK/until.new" "$CLOCK/until"
  wait_for '[ "$(cat "$CLOCK/now")" -ge "$(cat "$CLOCK/until")" ] || ! kill -0 "$pid" 2>/dev/null'
  "$real_sleep" 0.5
}
ended() { rc=0; wait "$pid" || rc=$?; pid=''; }
token() { cat "$TMP/run/forge-token" 2>/dev/null || echo none; }

start
wait_for '[ -e "$TMP/ready" ]'
check "start: says ready once the token is there" "--ready ghs_stub1" "$(cat "$TMP/ready")"
check "start: the token is for one repository, with mill's permissions" \
  '{"repositories":["sb"],"permissions":{"contents":"write","pull_requests":"write","checks":"read","statuses":"read","metadata":"read"}}' \
  "$(cat "$TMP/bodies")"
check "start: other accounts can't read the file" "-rw-r-----" "$(find "$TMP/run/forge-token" -exec ls -l {} + | cut -c1-10)"
minutes 39
check "39 minutes: the same token" ghs_stub1 "$(token)"
minutes 41
check "41 minutes: a fresh one" ghs_stub2 "$(token)"
check "nothing but the token in its directory" forge-token "$(ls -A "$TMP/run")"
kill -TERM "$pid"
echo 9999999999 >"$CLOCK/until"
ended
check "stop: exits 0, file gone" "0 none" "$rc $(token)"
check "stop: both tokens revoked" "ghs_stub2 ghs_stub1" "$(tr '\n' ' ' <"$TMP/revoked" | sed 's/ $//')"
check "no secret in any argv or in the output" 0 \
  "$(cat "$TMP/argv" "$TMP/out" | grep -cE 'ghs_|stub-service-account-token|PRIVATE KEY|Bearer' || true)"

start
wait_for '[ -e "$TMP/ready" ]'
touch "$TMP/op-broken"
minutes 45
check "renewal fails: keeps the old token and tries again" "ghs_stub1 yes" \
  "$(token) $(kill -0 "$pid" 2>/dev/null && echo yes || echo no)"
rm "$TMP/op-broken"
minutes 47
check "renewal works again: a fresh one" ghs_stub2 "$(token)"
touch "$TMP/op-broken" "$TMP/github-down"
minutes 110
ended
check "renewal keeps failing: exits 1 before the hour, file gone" "1 none 1" \
  "$rc $(token) $(grep -c "minutes old and can't be renewed" "$TMP/out")"
check "GitHub can't be reached to revoke: says so" yes "$(grep -q 'could not revoke' "$TMP/out" && echo yes || echo no)"

start op-broken
ended
check "first token fails: exits 1, never says ready, no file" "1 0 none" "$rc $(lines "$TMP/ready") $(token)"

start
wait_for '[ -e "$TMP/ready" ]'
check "each mint has a time limit" "timeout 120" "$(sort -u "$TMP/limits")"
touch "$TMP/mint-hangs"
minutes 45
check "a mint that runs out of time: keeps the old token and tries again" "ghs_stub1 yes" \
  "$(token) $(kill -0 "$pid" 2>/dev/null && echo yes || echo no)"
minutes 60
ended
check "and stops before the hour" "1 none" "$rc $(token)"

# back <minutes>: the clock jumps back that far, then one stubbed sleep happens.
back() {
  local now
  now=$(($(cat "$CLOCK/now") - $1 * 60))
  echo $((now + 30)) >"$CLOCK/until.new" && echo "$now" >"$CLOCK/now.new"
  mv "$CLOCK/until.new" "$CLOCK/until" && mv "$CLOCK/now.new" "$CLOCK/now"
  wait_for '[ "$(cat "$CLOCK/now")" -ge "$(cat "$CLOCK/until")" ] || ! kill -0 "$pid" 2>/dev/null'
  "$real_sleep" 0.5
}
start
wait_for '[ -e "$TMP/ready" ]'
back 60
check "the clock goes back an hour: renews at once" ghs_stub2 "$(token)"
touch "$TMP/op-broken"
back 60
ended
check "and when that renewal fails: exits 1, file gone" "1 none" "$rc $(token)"

start
wait_for '[ -e "$TMP/ready" ]'
mkdir "$TMP/run/forge-token.new"
minutes 41
ended
check "the file can't be written: exits 1 after one mint, file gone" "1 2 none" "$rc $(lines "$TMP/bodies") $(token)"
check "  and every token it minted is revoked" "ghs_stub1 ghs_stub2" "$(sort "$TMP/revoked" | tr '\n' ' ' | sed 's/ $//')"

# github-app-token --check: says what the App is and where it's installed, and never asks for a token.
for case in '200|[]|0 app: stub-app permissions: contents=write,metadata=read installed on: nothing ' \
  '200|[{"account":{"login":"someone"},"repository_selection":"selected"}]|0 app: stub-app permissions: contents=write,metadata=read installed on: someone (selected repositories) ' \
  '401|[]|1 '; do
  IFS='|' read -r code installations want <<<"$case"
  echo "$code" >"$TMP/app-code"
  echo "$installations" >"$TMP/installations"
  rm -f "$TMP"/{argv,bodies,op-broken}
  rc=0
  out=$(OP_SERVICE_ACCOUNT_TOKEN=stub-service-account-token "$here/github-app-token" --vault mill-runner --check 2>/dev/null) || rc=$?
  check "check, GitHub says $code $installations" "$want" "$rc $(tr '\n' ' ' <<<"$out" | sed 's/^ $//')"
  check "  and mints nothing, with no secret in an argv" "0 0" \
    "$(lines "$TMP/bodies") $(grep -cE 'access_tokens|PRIVATE KEY|Bearer' "$TMP/argv" || true)"
done

# What github-app-token refuses, before it reads anything.
for args in '--permissions contents=write,workflows=write sb' '--permissions workflows=read sb' \
  '--permissions contents=admin sb' '--permissions {} sb' '--vault ../x sb' '--vault a/b sb' '--vault sb' \
  '--owner x sb' '--vault mill-runner' '--vault mill-runner sb cq' '--check sb'; do
  rm -f "$TMP/argv"
  rc=0
  # shellcheck disable=SC2086 # the words are the arguments
  "$here/github-app-token" $args >/dev/null 2>&1 || rc=$?
  check "minter refuses [$args]" "1 0" "$rc $(lines "$TMP/argv")"
done

[ "$fails" -eq 0 ] || exit 1
