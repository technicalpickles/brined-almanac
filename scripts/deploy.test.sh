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

cat >"$TMP/bin/docker" <<STUB
#!/usr/bin/env bash
printf 'docker %s\n' "\$*" >>"$LOG"
case "\$*" in
  *"ps -q --status running db"*) ;;
  "image inspect "*) [ -z "\${MISSING_IMAGE:-}" ] || [[ "\$*" != *"\$MISSING_IMAGE"* ]] || exit 1 ;;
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
cp "$here/deploy" "$REPO/scripts/deploy"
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

STATE_DIR=$TMP/state
export BRINED_ALMANAC_STATE=$STATE_DIR
export BRINED_ALMANAC_OP_TOKEN=stub-token
export PATH="$TMP/bin:$PATH"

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
}
called() { grep -c -- "$1" "$LOG" || true; }

# mode-guard: refuses before any build or vault call, and says where it looked.
for bad in 'ALMANAC_MODE=Live' 'ALMANAC_MODE=lve' 'ALMANAC_MODE=dry-run' 'ALMANAC_MODE=' 'ALMANAC_MODE=live-ish'; do
  state "$bad"
  run_deploy
  check "mode [$bad]: refused before docker, op and collect" "1 0" "$rc $(wc -l <"$LOG" | tr -d ' ')"
  check "mode [$bad]: names the file it read" "1" "$(grep -c "$STATE_DIR/prod.env" "$TMP/err" || true)"
done

state 'PULL_HOST=h'
run_deploy
check "mode missing: refused, says missing" "1 0 1" "$rc $(wc -l <"$LOG" | tr -d ' ') $(grep -c 'is missing\|empty-or-missing' "$TMP/err" || true)"

state 'ALMANAC_MODE=live' 'ALMANAC_MODE=dry-run'
run_deploy
check "mode: the last assignment wins, so a later dry-run refuses" "1" "$rc"

state 'ALMANAC_MODE=dry-run' 'ALMANAC_MODE=live'
run_deploy
check "mode: a later live passes" "0" "$rc"

for ok in 'ALMANAC_MODE=live' 'ALMANAC_MODE="live"' "ALMANAC_MODE='live'"; do
  state "$ok"
  run_deploy
  check "mode [$ok]: accepted, builds ran" "0 yes" "$rc $([ "$(called 'docker build')" = 2 ] && echo yes || echo no)"
done

[ "$fails" -eq 0 ] || exit 1
