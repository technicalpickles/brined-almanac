#!/usr/bin/env bash
set -euo pipefail

# scripts/mill-mcp against a stub orb. What it runs in the VM runs here, with the VM's two places for
# mill moved to a temporary directory.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/bin"

cat >"$TMP/bin/orb" <<'STUB'
#!/usr/bin/env bash
echo "$*" | head -1 >>"$CASE/calls"
case "$1" in
  status) exit "$(cat "$CASE/status")" ;;
  list)
    [ ! -e "$CASE/list-broken" ] || { echo "no answer" >&2; exit 1; }
    cat "$CASE/list" ;;
  -m)
    [ "$2 $3 $4 $5 $6" = "trial -u mill sh -c" ] && [ $# = 7 ] || exit 64
    pwd >"$CASE/cwd"
    exec sh -c "$(sed "s|/usr/local/bin/|$CASE/root/|g; s|/home/mill/bin/|$CASE/home/|g; s|/run/mill/|$CASE/run/|g" <<<"$7")" ;;
  *) exit 64 ;;
esac
STUB
chmod +x "$TMP/bin/orb"

fails=0
check() {
  if [ "$2" = "$3" ]; then echo "ok   $1"; else
    echo "FAIL $1: want [$2] got [$3]"
    fails=$((fails + 1))
  fi
}
# put_mill <root|home>: a mill there that says where it is and how it was called, then echoes stdin.
put_mill() {
  mkdir -p "$CASE/$1"
  # shellcheck disable=SC2016 # for the stub's shell
  printf '#!/bin/sh\necho "%s $*"\necho "${MILL_SOCKET-unset}" >"$CASE/socket"\ncat\nexit 7\n' "$1" >"$CASE/$1/mill"
  chmod +x "$CASE/$1/mill"
}
# A new case: OrbStack runs, with the VMs trial, up, and other, stopped. No mill in either.
new() {
  CASE=$(mktemp -d "$TMP/case.XXXXXX")
  export CASE
  echo 0 >"$CASE/status"
  printf 'trial   running  ubuntu  noble  arm64\nother  stopped  ubuntu  noble  arm64\n' >"$CASE/list"
  : >"$CASE/calls"
}
run() {
  rc=0
  echo '{"id":1}' | PATH="${path:-$TMP/bin:$PATH}" "$here/mill-mcp" "$@" >"$CASE/out" 2>"$CASE/err" || rc=$?
}
entered() { if grep -q '^-m' "$CASE/calls"; then echo entered; else echo untouched; fi; }
# refused <name> <status> <stderr>: nothing on stdout, which is the protocol's, and no VM entered.
refused() { check "$1" "$2 [$3] [] untouched" "$rc [$(cat "$CASE/err")] [$(cat "$CASE/out")] $(entered)"; }

new
put_mill root
put_mill home
run trial
check "root's mill serves, on this stdin and stdout, with its exit status" $'7 root mcp\n{"id":1}' "$rc $(cat "$CASE/out")"
check "from a directory the VM has" / "$(cat "$CASE/cwd")"
check "with no store under /run, mill finds it by itself" unset "$(cat "$CASE/socket")"

new
put_mill root
mkdir "$CASE/run"
touch "$CASE/run/mill.sock"
run trial
check "a store under /run/mill is the one it uses" "$CASE/run/mill.sock" "$(cat "$CASE/socket")"

new
put_mill home
run trial
check "without one, the mill in user mill's home" $'7 home mcp\n{"id":1}' "$rc $(cat "$CASE/out")"

new
run trial
check "no mill in the VM" "1 [mill-mcp: no mill in this VM, at /usr/local/bin or /home/mill/bin] []" \
  "$rc [$(cat "$CASE/err")] [$(cat "$CASE/out")]"

new
run
refused "no VM named: no default" 2 "mill-mcp: usage: scripts/mill-mcp <vm>"
run ""
check "an empty name" 2 "$rc"
run trial other
check "two names" 2 "$rc"

new
run other
refused "a stopped VM isn't started" 1 "mill-mcp: the VM other is stopped, and this doesn't start it"
new
run tria
refused "an unknown VM, though another starts like it" 1 "mill-mcp: no VM named tria"
new
run -u
refused "a flag is no VM" 1 "mill-mcp: no VM named -u"

new
echo 1 >"$CASE/status"
run trial
refused "OrbStack stopped" 1 "mill-mcp: OrbStack isn't running"
check "and orb list, which would start it, isn't called" status "$(cat "$CASE/calls")"
new
touch "$CASE/list-broken"
run trial
refused "orb list fails" 1 $'no answer\nmill-mcp: orb list failed'

new
path=/usr/bin:/bin
run trial
refused "no orb" 1 "mill-mcp: orb not found; install OrbStack"

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "all passed"
