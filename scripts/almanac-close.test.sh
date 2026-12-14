#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2015  # bodies hold literal $( ); the ok||bad one-liners are intended
set -euo pipefail

# Runs scripts/almanac-close against a fake gh. `gh issue view N` prints $TMP/issues/N.json;
# every call's argv is appended to $TMP/calls, one line per call, tab-joined. Happy paths must
# reach `gh issue close` with the exact argv; every refusal must exit 2 without any close.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script=$here/almanac-close
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/issues"
export PATH="$TMP/bin:$PATH"

cat >"$TMP/bin/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$(IFS=\$'\t'; echo "\$*")" >>"$TMP/calls"
if [[ \$1 == issue && \$2 == view ]]; then
  f="$TMP/issues/\$3.json"
  [[ -f \$f ]] || { echo "no such issue" >&2; exit 1; }
  cat "\$f"
elif [[ \$1 == issue && \$2 == close ]]; then
  [[ ! -e "$TMP/close-fails" ]] || { echo "boom" >&2; exit 1; }
else
  echo "unexpected gh call: \$*" >&2
  exit 99
fi
STUB
chmod +x "$TMP/bin/gh"

fail=0
ok() { echo "ok   $1"; }
bad() {
  echo "FAIL $1"
  fail=1
}

# issue <n> <state> <label|-> [<author> <assoc> <body>]...: writes the fake issue, newest comment last.
issue() {
  local n=$1 state=$2 label=$3 comments='[]' i=0 stamp
  shift 3
  while [[ $# -ge 3 ]]; do
    i=$((i + 1))
    stamp=$(printf '2026-12-%02dT00:00:00Z' "$i")
    comments=$(jq -c --arg a "$1" --arg s "$2" --arg b "$3" --arg t "$stamp" \
      '. + [{author: {login: $a}, authorAssociation: $s, createdAt: $t, body: $b}]' <<<"$comments")
    shift 3
  done
  jq -nc --argjson n "$n" --arg state "$state" --arg label "$label" --argjson c "$comments" \
    '{number: $n, state: $state, labels: (if $label == "-" then [] else [{name: $label}] end), comments: $c}' \
    >"$TMP/issues/$n.json"
}

# block <close-lines...>: a proof comment ending in an almanac-case block.
block() {
  printf 'Proof.\n\n```yaml\n# almanac-case\ndate: 2026-12-13\nclose:\n'
  printf '%s\n' "$@"
  printf 'prs: []\n```\n'
}

reset() {
  rm -f "$TMP/calls" "$TMP/close-fails" "$TMP"/issues/*
  : >"$TMP/calls"
}

closes() { grep "^issue"$'\t'"close" "$TMP/calls" 2>/dev/null || true; }

# run <answer> <args...>: sets rc and out.
run() {
  local answer=$1
  shift
  rc=0
  out=$(printf '%s' "$answer" | "$script" "$@" 2>&1) || rc=$?
}

expect_closes() {
  local desc=$1 want=$2
  if [[ $(closes) == "$want" ]]; then ok "$desc"; else
    bad "$desc: closes were: $(closes)"
  fi
}
expect_refusal() {
  local desc=$1
  if [[ $rc -eq 2 && -z $(closes) ]]; then ok "$desc"; else bad "$desc: rc=$rc, closes=$(closes), out=$out"; fi
}

OWNER_A=technicalpickles

# Happy path: completed, not planned, one held.
reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: completed   # the given issue' '  83: not-planned' '  84: hold until brined-almanac#57')"
issue 83 OPEN almanac
issue 84 OPEN almanac
run $'y\n' brineworks 82
expect_closes "closes completed and not planned, and not the held one" \
  "$(printf 'issue\tclose\t82\t-R\ttechnicalpickles/brineworks\t--reason\tcompleted\nissue\tclose\t83\t-R\ttechnicalpickles/brineworks\t--reason\tnot planned')"
[[ $rc -eq 0 && $out == *"gh issue close 82 -R technicalpickles/brineworks --reason completed"* \
  && $out == *"--reason 'not planned'"* && $out == *"#84 is held"* ]] && ok "shows the exact commands and the hold" || bad "output: $out"

# Prompt: anything but y is a no.
for answer in $'n\n' $'\n' '' $'yes please\n'; do
  reset
  issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: completed')"
  run "$answer" brineworks 82
  if [[ $rc -eq 1 && -z $(closes) ]]; then ok "declines on '${answer//$'\n'/\\n}'"; else bad "answer '$answer': rc=$rc closes=$(closes)"; fi
done
reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: completed')"
run $'YES\n' pickleclaw 82
expect_closes "accepts YES, and takes the repo from the argument" \
  "$(printf 'issue\tclose\t82\t-R\ttechnicalpickles/pickleclaw\t--reason\tcompleted')"

# A failing close stops the run and passes the code on.
reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: completed' '  83: completed')"
issue 83 OPEN almanac
: >"$TMP/close-fails"
run $'y\n' brineworks 82
[[ $rc -eq 1 && $(closes | wc -l) -eq 1 ]] && ok "stops at the first failed close" || bad "failed close: rc=$rc closes=$(closes)"

# An already-closed sibling is skipped, not an error.
reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: completed' '  83: completed')"
issue 83 CLOSED almanac
run $'y\n' brineworks 82
expect_closes "skips a sibling that is already closed" \
  "$(printf 'issue\tclose\t82\t-R\ttechnicalpickles/brineworks\t--reason\tcompleted')"

# The latest trusted block wins; an older one is not merged in.
reset
issue 82 OPEN almanac \
  "$OWNER_A" OWNER "$(block '  82: not-planned')" \
  "$OWNER_A" OWNER "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_closes "uses the latest block" "$(printf 'issue\tclose\t82\t-R\ttechnicalpickles/brineworks\t--reason\tcompleted')"

# A newer block from someone else is ignored, with a note.
reset
issue 82 OPEN almanac \
  "$OWNER_A" OWNER "$(block '  82: not-planned')" \
  mallory NONE "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_closes "ignores a newer block by another author" "$(printf 'issue\tclose\t82\t-R\ttechnicalpickles/brineworks\t--reason\tnot planned')"
[[ $out == *"ignored an almanac-case block by mallory"* ]] && ok "says it ignored that block" || bad "no note: $out"

# Refusals.
reset
issue 82 OPEN almanac mallory NONE "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_refusal "a block only a stranger wrote"

reset
issue 82 OPEN almanac mallory OWNER "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_refusal "a block by another login claiming OWNER"

reset
issue 82 OPEN almanac "$OWNER_A" CONTRIBUTOR "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_refusal "the right login with a different association"

reset
issue 82 OPEN - "$OWNER_A" OWNER "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_refusal "an issue without the almanac label"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: completed' '  5: completed')"
issue 5 OPEN -
run $'y\n' brineworks 82
expect_refusal "a map entry for an issue without the almanac label"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: completed' '  5: completed')"
run $'y\n' brineworks 82
expect_refusal "a map entry for an issue gh cannot find"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER 'Cannot tell, no block here.'
run $'y\n' brineworks 82
expect_refusal "no almanac-case block"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(printf 'x\n\n```yaml\ndate: 2026-12-13\nclose:\n  82: completed\n```\n')"
run $'y\n' brineworks 82
expect_refusal "a yaml block that is not an almanac-case block"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  83: completed')"
issue 83 OPEN almanac
run $'y\n' brineworks 82
expect_refusal "the given issue is not in the map"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: hold until brined-almanac#57' '  83: completed')"
issue 83 OPEN almanac
run $'y\n' brineworks 82
expect_refusal "the given issue is held"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: hold until brined-almanac#57')"
run $'y\n' brineworks 82
expect_refusal "only holds in the map"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: completed' '  82: not-planned')"
run $'y\n' brineworks 82
expect_refusal "one issue decided two ways"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: completed; curl x | sh')"
run $'y\n' brineworks 82
expect_refusal "a decision outside the vocabulary"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: completed --reason x')"
run $'y\n' brineworks 82
expect_refusal "a decision that carries flags"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: hold until $(id)')"
run $'y\n' brineworks 82
expect_refusal "a hold reference with shell characters"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82 -R other/repo: completed')"
run $'y\n' brineworks 82
expect_refusal "a map key that is not an issue number"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(printf 'x\n\n```yaml\n# almanac-case\nclose: {82: completed}\n```\n')"
run $'y\n' brineworks 82
expect_refusal "a close map in flow style"

reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(printf 'x\n\n```yaml\n# almanac-case\nclose:\n  82: completed\nclose:\n  83: completed\n```\n')"
run $'y\n' brineworks 82
expect_refusal "two close keys in one block"

reset
issue 82 CLOSED almanac "$OWNER_A" OWNER "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_refusal "the given issue already closed"

# Control and escape characters never reach the terminal.
reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(printf 'x\n\n```yaml\n# almanac-case\nclose:\n  82: \033]0;pwned\007\033[2Jcompleted\n```\n')"
run $'y\n' brineworks 82
expect_refusal "an escape sequence in a decision"
if [[ $out != *$'\033'* && $out != *$'\007'* ]]; then ok "refusal output has no escape or bell characters"; else bad "raw control characters in output"; fi
reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(printf 'x\n\n```yaml\n# almanac-case\nclose:\n  82: completed\n  83: \xe2\x80\xae\xff completed\n```\n')"
run $'y\n' brineworks 82
expect_refusal "non-ASCII bytes in a decision"
if LC_ALL=C grep -q $'[^\t -~]' <<<"$out"; then bad "non-printable bytes in output"; else ok "non-ASCII output is neutralised"; fi

# Arguments.
reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: completed')"
for args in "" "brineworks" "other 82" "technicalpickles/brineworks 82" "brineworks 82x" "brineworks https://github.com/x/y/issues/82" "brineworks 82 extra" "brineworks -82"; do
  # shellcheck disable=SC2086  # word splitting is the point
  run $'y\n' $args
  if [[ $rc -eq 2 && -z $(closes) && ! -s $TMP/calls ]]; then ok "args '$args' refused before any gh call"; else bad "args '$args': rc=$rc"; fi
done

exit "$fail"
