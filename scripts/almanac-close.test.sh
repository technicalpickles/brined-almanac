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
mkdir -p "$TMP/bin" "$TMP/issues" "$TMP/comments"
export PATH="$TMP/bin:$PATH"

cat >"$TMP/bin/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$(IFS=\$'\t'; echo "\$*")" >>"$TMP/calls"
if [[ \$1 == issue && \$2 == view ]]; then
  f="$TMP/issues/\$3.json"
  [[ -f \$f ]] || { echo "no such issue" >&2; exit 1; }
  cat "\$f"
elif [[ \$1 == api && \$2 == --paginate && \$3 =~ ^repos/technicalpickles/[a-z]+/issues/([0-9]+)/comments\$ ]]; then
  f="$TMP/comments/\${BASH_REMATCH[1]}.json"
  [[ -f \$f ]] || { echo "no comments" >&2; exit 1; }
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

# issue <n> <state> <label|-> [<login> <assoc> <body>]...: writes the fake issue and its REST comments,
# oldest first. A login ending in [bot] is type Bot, any other is User, unless FORCE_TYPE is set;
# PVA, if set, is the performed_via_github_app slug. PAGE=<k> splits the comments into pages of k.
issue() {
  local n=$1 state=$2 label=$3 comments='[]' i=0 stamp kind
  shift 3
  while [[ $# -ge 3 ]]; do
    i=$((i + 1))
    stamp=$(printf '2026-12-%02dT00:00:00Z' "$i")
    kind=User
    [[ $1 != *'[bot]' ]] || kind=Bot
    kind=${FORCE_TYPE:-$kind}
    comments=$(jq -c --arg a "$1" --arg k "$kind" --arg s "$2" --arg b "$3" --arg t "$stamp" --arg pva "${PVA:-}" \
      '. + [{user: {login: $a, type: $k}, author_association: $s, created_at: $t, body: $b,
             performed_via_github_app: (if $pva == "" then null else {slug: $pva} end)}]' <<<"$comments")
    shift 3
  done
  jq -nc --argjson n "$n" --arg state "$state" --arg label "$label" \
    '{number: $n, state: $state, labels: (if $label == "-" then [] else [{name: $label}] end)}' \
    >"$TMP/issues/$n.json"
  jq -c --argjson k "${PAGE:-1000}" '[range(0; length; $k) as $s | .[$s:$s+$k]] | .[]' <<<"$comments" >"$TMP/comments/$n.json"
  [[ -s $TMP/comments/$n.json ]] || echo '[]' >"$TMP/comments/$n.json"
}

# block <close-lines...>: a proof comment ending in an almanac-case block.
block() {
  printf 'Proof.\n\n```yaml\n# almanac-case\ndate: 2026-12-13\nclose:\n'
  printf '%s\n' "$@"
  printf 'prs: []\n```\n'
}

reset() {
  rm -f "$TMP/calls" "$TMP/close-fails" "$TMP"/issues/* "$TMP"/comments/*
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
BOT=technicalpickles-almanac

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

# The farmhand App's bot is trusted, and the newest trusted block wins across both authors.
reset
issue 82 OPEN almanac "${BOT}[bot]" NONE "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_closes "accepts a block by the App's bot" "$(printf 'issue\tclose\t82\t-R\ttechnicalpickles/brineworks\t--reason\tcompleted')"
reset
PVA=$BOT issue 82 OPEN almanac "${BOT}[bot]" NONE "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_closes "accepts the bot when performed_via_github_app names the slug" "$(printf 'issue\tclose\t82\t-R\ttechnicalpickles/brineworks\t--reason\tcompleted')"
reset
issue 82 OPEN almanac \
  "$OWNER_A" OWNER "$(block '  82: not-planned')" \
  "${BOT}[bot]" NONE "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_closes "the bot's newer block beats Josh's older one" "$(printf 'issue\tclose\t82\t-R\ttechnicalpickles/brineworks\t--reason\tcompleted')"
reset
issue 82 OPEN almanac \
  "${BOT}[bot]" NONE "$(block '  82: completed')" \
  "$OWNER_A" OWNER "$(block '  82: not-planned')"
run $'y\n' brineworks 82
expect_closes "Josh's newer block beats the bot's older one" "$(printf 'issue\tclose\t82\t-R\ttechnicalpickles/brineworks\t--reason\tnot planned')"
reset
PAGE=2 issue 82 OPEN almanac \
  "${BOT}[bot]" NONE "$(block '  82: not-planned')" \
  mallory NONE 'noise one' mallory NONE 'noise two' mallory NONE 'noise three' \
  "${BOT}[bot]" NONE "$(block '  82: completed')"
[[ $(wc -l <"$TMP/comments/82.json") -gt 1 ]] || bad "fixture did not split into pages"
run $'y\n' brineworks 82
expect_closes "reads every page of comments, newest block last" "$(printf 'issue\tclose\t82\t-R\ttechnicalpickles/brineworks\t--reason\tcompleted')"
reset
PAGE=2 issue 82 OPEN almanac \
  "$OWNER_A" OWNER "$(block '  82: completed')" \
  mallory NONE 'noise one' mallory NONE 'noise two' mallory NONE 'noise three'
run $'y\n' brineworks 82
expect_closes "finds a trusted block on the first page of several" "$(printf 'issue\tclose\t82\t-R\ttechnicalpickles/brineworks\t--reason\tcompleted')"

# Refusals.
reset
issue 82 OPEN almanac "$BOT" NONE "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_refusal "a human account named like the bot, without [bot]"
reset
issue 82 OPEN almanac "$BOT" OWNER "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_refusal "a human account named like the bot, claiming OWNER"
reset
FORCE_TYPE=User issue 82 OPEN almanac "${BOT}[bot]" NONE "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_refusal "the bot's login with user type User"
reset
FORCE_TYPE=Bot issue 82 OPEN almanac "$BOT" NONE "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_refusal "the slug without the [bot] suffix, even typed Bot"
reset
issue 82 OPEN almanac other-app[bot] NONE "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_refusal "a different bot"
reset
issue 82 OPEN almanac "${BOT}-evil[bot]" NONE "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_refusal "a bot whose name extends the slug"
reset
PVA=other-app issue 82 OPEN almanac "${BOT}[bot]" NONE "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_refusal "the bot's login with another app's slug in performed_via_github_app"
reset
FORCE_TYPE=Bot issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_refusal "Josh's login typed Bot"
reset
issue 82 OPEN almanac "$OWNER_A" OWNER "$(block '  82: not-planned')" mallory NONE "$(block '  82: completed')"
run $'y\n' brineworks 82
expect_closes "a stranger's newest block does not hide the older trusted one" \
  "$(printf 'issue\tclose\t82\t-R\ttechnicalpickles/brineworks\t--reason\tnot planned')"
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
