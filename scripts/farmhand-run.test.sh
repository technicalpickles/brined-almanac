#!/usr/bin/env bash
set -euo pipefail

# Runs scripts/farmhand-run once per scenario with stub claude, gh, op and git on a temp PATH.
# Each stub logs its argv to $TMP/calls; exit codes come from the RC variables set per case.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$here/.." && pwd)
TMP=$(mktemp -d)
trap 'chmod -R u+rw "$TMP"; rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin" "$TMP/home"
SECRET=stub-secret-value-9f3a

# claude: auth status, plugin list and the -p run. The -p run prints stream-json to stdout.
cat >"$TMP/bin/claude" <<STUB
#!/usr/bin/env bash
printf 'claude %s\n' "\$*" >>"$TMP/calls"
case "\$1 \$2" in
  "auth status") echo "{\"loggedIn\":\${CLAUDE_LOGGED_IN:-true}}" ;;
  "plugin list") echo '[{"id":"pstack@stub","enabled":true}]' ;;
  *)
    printf 'state=%s gh=%s optf=%s opsa=%s\n' "\${BRINED_ALMANAC_STATE:-}" "\${GH_TOKEN:-}" "\${OP_TOKEN_FILE:-unset}" "\${OP_SERVICE_ACCOUNT_TOKEN:-unset}" >>"$TMP/claude-env"
    # Keep the settings file the run was given: the wrapper may delete a temp one afterwards.
    while [ \$# -gt 0 ]; do
      if [ "\$1" = --settings ]; then
        printf '%s\n' "\$2" >"$TMP/settings-arg"
        cp "\$2" "$TMP/settings-seen"
      fi
      shift
    done
    echo '{"type":"system","subtype":"init","model":"stub"}'
    printf '{"type":"result","subtype":"success","is_error":%s,"num_turns":1,"total_cost_usd":0,"usage":{},"permission_denials":[],"result":"done"}\n' "\${CLAUDE_IS_ERROR:-false}"
    ;;
esac
STUB

cat >"$TMP/bin/gh" <<STUB
#!/usr/bin/env bash
printf 'gh %s\n' "\$*" >>"$TMP/calls"
case "\$1 \$2" in
  "auth status") exit "\${GH_AUTH_RC:-0}" ;;
  # One unworked report unless the case sets GH_ISSUES.
  "issue list") if [ -n "\${GH_ISSUES:-}" ]; then echo "\$GH_ISSUES"; else echo '[{"number":1,"url":"u1","comments":[]}]'; fi ;;
esac
STUB

cat >"$TMP/bin/op" <<STUB
#!/usr/bin/env bash
printf 'op %s\n' "\$*" >>"$TMP/calls"
if [ -z "\${OP_SERVICE_ACCOUNT_TOKEN:-}" ]; then
  echo "op stub: OP_SERVICE_ACCOUNT_TOKEN not in environment" >&2
  exit 1
fi
# item list: the vault's items, [] unless the case sets OP_ITEMS; OP_LIST_RC fails it.
case "\$*" in "item list "*)
  [ "\${OP_LIST_RC:-0}" = 0 ] || exit "\$OP_LIST_RC"
  echo "\${OP_ITEMS:-[]}"
  exit 0 ;;
esac
case "\$*" in *claude-setup-token*) if [ -n "\${OP_CLAUDE_VALUE:-}" ]; then printf '%s\n' "\$OP_CLAUDE_VALUE"; exit 0; fi ;; esac
if [ "\${OP_RC:-0}" != 0 ]; then
  echo "$SECRET"
  echo "$SECRET" >&2
  exit "\$OP_RC"
fi
echo "$SECRET"
STUB

# git: HEAD is whatever $TMP/head holds. The first GIT_FETCH_FAILS fetches fail the way a TLS blip
# does. GIT_RC fails the merge. With GIT_MOVES set, a merge moves HEAD and atomically replaces the
# wrapper copy in \$2 (the -C dir) with one that announces itself, the way a real pull swaps in a
# new file under a running bash.
cat >"$TMP/bin/git" <<STUB
#!/usr/bin/env bash
printf 'git %s\n' "\$*" >>"$TMP/calls"
case "\$3" in
  rev-parse) cat "$TMP/head" 2>/dev/null || echo old ;;
  fetch)
    n=\$(( \$(cat "$TMP/fetches" 2>/dev/null || echo 0) + 1 ))
    echo "\$n" >"$TMP/fetches"
    if [ "\$n" -le "\${GIT_FETCH_FAILS:-0}" ]; then
      echo "fatal: unable to access 'https://github.com/x/y/': gnutls_handshake() failed: The TLS connection was non-properly terminated." >&2
      exit 128
    fi
    ;;
  merge)
    [ "\${GIT_RC:-0}" = 0 ] || exit "\$GIT_RC"
    if [ -n "\${GIT_MOVES:-}" ]; then
      echo new >"$TMP/head"
      sed '2a\\
echo "new wrapper running"' "\$2/scripts/farmhand-run" >"\$2/scripts/.next"
      chmod +x "\$2/scripts/.next"
      mv "\$2/scripts/.next" "\$2/scripts/farmhand-run"
    fi
    ;;
esac
STUB
chmod +x "$TMP/bin"/*
# scripts/budget-check runs on the real interpreter. Resolve it before HOME moves: a version
# manager's python3 shim reads config from HOME and fails under the temp one.
ln -s "$(python3 -c 'import sys; print(sys.executable)')" "$TMP/bin/python3"

export PATH="$TMP/bin:$PATH"
export HOME="$TMP/home"
export ALMANAC_RUNNER_ENV="$TMP/env"
export ALMANAC_WORK_LOG_DIR="$TMP/log"
export ALMANAC_BUDGET_TRANSCRIPTS="$TMP/transcripts"
export BRINED_ALMANAC_STATE="$TMP/state"
export ALMANAC_FETCH_RETRY_SECS=0
# The wrapper's trust check reads this; the repo path is computed here, not committed.
jq -n --arg d "$repo_root" '{projects: {($d): {hasTrustDialogAccepted: true}}}' >"$HOME/.claude.json"
printf 'op-token-stub' >"$TMP/op-token"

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

# reset clears per-case state and the RC knobs; reset 1 also writes the runner env file.
reset() {
  rm -rf "$TMP/log" "$TMP/transcripts" "$TMP/calls" "$TMP/claude-env" "$TMP/env" "$TMP/settings-arg" "$TMP/settings-seen"
  mkdir -p "$TMP/transcripts"
  touch "$TMP/calls"
  rm -f "$TMP/head" "$TMP/fetches"
  unset OP_ITEMS OP_LIST_RC MINTER_RC GH_AUTH_RC GH_ISSUES OP_RC GIT_RC GIT_FETCH_FAILS GIT_MOVES OP_CLAUDE_VALUE CLAUDE_IS_ERROR CLAUDE_LOGGED_IN
  if [ "${1:-0}" = 1 ]; then
    cat >"$TMP/env" <<ENV
BRINED_ALMANAC_STATE=$TMP/state
ALMANAC_BUDGET_TRANSCRIPTS=$TMP/transcripts
ALMANAC_WORK_LOG_DIR=$TMP/log
OP_TOKEN_FILE=$TMP/op-token
ENV
  fi
}

run_wrapper() {
  rc=0
  out=$("$here/farmhand-run" "$@" 2>&1) || rc=$?
}

marker() { if [ -e "$TMP/log/.last-ok-brineworks" ]; then echo marker; else echo none; fi; }
called() { grep -c "^$1 " "$TMP/calls" || true; }
pulls() { grep -c "^git .* merge " "$TMP/calls" || true; }
fetches() { grep -c "^git .* fetch " "$TMP/calls" || true; }

# copy_repo puts a trusted copy of the wrapper and what it reads in $TMP/repo, for cases that change
# files next to the wrapper; drop_repo removes it and the trust entry.
copy_repo() {
  mkdir -p "$TMP/repo/scripts" "$TMP/repo/.claude"
  cp "$here/farmhand-run" "$here/budget-check" "$TMP/repo/scripts/"
  cp "$repo_root/budget.toml" "$TMP/repo/"
  cp "$repo_root/.claude/settings.json" "$repo_root/.claude/runner-settings.json" "$TMP/repo/.claude/"
  cp "$HOME/.claude.json" "$TMP/claude.json.bak"
  jq --arg d "$(cd "$TMP/repo" && pwd)" '.projects[$d] = {hasTrustDialogAccepted: true}' \
    "$TMP/claude.json.bak" >"$HOME/.claude.json"
}
drop_repo() {
  rm -rf "$TMP/repo"
  mv "$TMP/claude.json.bak" "$HOME/.claude.json"
}

reset
touch "$TMP/transcripts/live.jsonl"
run_wrapper --when-idle brineworks
check "skip-budget" "0 marker" "$rc $(marker)"

# Which window applies depends on the hour the test runs, so only check it is one budget.toml names.
check "skip-budget-logged" "1 brineworks skip true" \
  "$(wc -l <"$TMP/log/ticks.jsonl" | tr -d ' ') $(jq -r '"\(.target) \(.decision) \(.window | IN("07-24", "00-07"))"' "$TMP/log/ticks.jsonl")"

# A budget.toml that doesn't parse fails the tick, with no marker and no run. The wrapper reads the
# config next to itself, so this case runs a copy of the scripts beside a broken one.
reset
copy_repo
printf 'timezone = "UTC"\n' >"$TMP/repo/budget.toml"
rc=0
out=$("$TMP/repo/scripts/farmhand-run" --when-idle brineworks 2>&1) || rc=$?
check "budget-config-invalid" "1 none 0 1" \
  "$rc $(marker) $(grep -c '^claude -p' "$TMP/calls" || true) $(grep -c 'budget.toml is invalid' <<<"$out" || true)"
drop_repo

reset
export GH_ISSUES='[]'
run_wrapper --when-idle brineworks
check "skip-nothing-unworked" "0 marker" "$rc $(marker)"

# The awaiting file lists open reports with comments, oldest latest comment first, and is written
# even when the budget rule skips the tick.
reset
export GH_ISSUES='[
  {"number":1,"url":"u1","comments":[]},
  {"number":2,"url":"u2","comments":[{"createdAt":"2026-12-05T10:00:00Z"},{"createdAt":"2026-12-06T09:00:00Z"}]},
  {"number":3,"url":"u3","comments":[{"createdAt":"2026-12-04T08:00:00Z"}]}]'
touch "$TMP/transcripts/live.jsonl"
run_wrapper --when-idle brineworks
check "awaiting-written-on-budget-skip" "0 brineworks 2 3,2 u3 2026-12-06T09:00:00Z true 0" \
  "$rc $(jq -r '"\(.repo) \(.count) \([.reports[].number] | join(",")) \(.reports[0].url) \(.reports[1].latest_comment_at) \(.checked_at | type == "number")"' "$TMP/log/.awaiting-brineworks") $(grep -c '^claude -p' "$TMP/calls" || true)"

# A hold comes from the report's own line in the latest almanac-case block. A later comment
# without one leaves it, an older block's hold is replaced, and a report with no hold line gets null.
reset
U2=9ede4a4b-b96a-4d69-9ebd-5c2ad4be57bb
export GH_ISSUES='[
  {"number":2,"url":"u2","comments":[
    {"createdAt":"2026-12-01T00:00:00Z","body":"# almanac-case\nclose:\n  2: hold until aaaaaaaa"},
    {"createdAt":"2026-12-05T00:00:00Z","body":"# almanac-case\nclose:\n  12: hold until bbbbbbbb\n  2: hold until '"$U2"'"},
    {"createdAt":"2026-12-06T00:00:00Z","body":"thanks, will look"}]},
  {"number":3,"url":"u3","comments":[{"createdAt":"2026-12-04T00:00:00Z","body":"# almanac-case\nclose:\n  3: hold until cccccccc"}]},
  {"number":4,"url":"u4","comments":[{"createdAt":"2026-12-04T00:00:00Z","body":"# almanac-case\nclose:\n  4: completed\n  14: hold until dddddddd"}]}]'
run_wrapper --when-idle brineworks
check "awaiting-holds" "0 3:cccccccc 4:null 2:$U2" \
  "$rc $(jq -r '[.reports[] | "\(.number):\(.hold)"] | join(" ")' "$TMP/log/.awaiting-brineworks")"

# A hold can be a skift ref. A slug that starts with hex digits isn't read as a uuid prefix.
reset
export GH_ISSUES='[
  {"number":5,"url":"u5","comments":[{"createdAt":"2026-12-04T00:00:00Z","body":"# almanac-case\nclose:\n  5: hold until brined-almanac#57"}]},
  {"number":6,"url":"u6","comments":[{"createdAt":"2026-12-05T00:00:00Z","body":"# almanac-case\nclose:\n  6: hold until deadbeef#3"}]}]'
run_wrapper --when-idle brineworks
check "awaiting-skift-holds" "0 5:brined-almanac#57 6:deadbeef#3" \
  "$rc $(jq -r '[.reports[] | "\(.number):\(.hold)"] | join(" ")' "$TMP/log/.awaiting-brineworks")"

reset
export GH_ISSUES='[]'
run_wrapper --when-idle brineworks
check "awaiting-empty" "0 0 []" "$rc $(jq -c '"\(.count) \(.reports)"' -r "$TMP/log/.awaiting-brineworks")"

# A write that fails fails the tick, loudly, so farmhand-age notices.
reset
mkdir -p "$TMP/log/.awaiting-brineworks.tmp"
run_wrapper --when-idle brineworks
check "awaiting-write-fails" "1 none 1" "$rc $(marker) $(grep -c 'could not write .*awaiting-brineworks' <<<"$out" || true)"

reset
run_wrapper --when-idle brineworks
summary=nosummary
compgen -G "$TMP/log/*.summary.json" >/dev/null && summary=summary
check "run-ok" "0 marker summary" "$rc $(marker) $summary"

reset
export CLAUDE_IS_ERROR=true
run_wrapper --when-idle brineworks
check "run-error" "1 none 1" "$rc $(marker) $(grep -c 'farmhand-run: error (success) turns=' <<<"$out" || true)"

reset
export GH_AUTH_RC=1
run_wrapper --when-idle brineworks
check "gh-auth-fails" "1 none" "$rc $(marker)"

reset 1
export OP_RC=1
run_wrapper --when-idle brineworks
named=$(grep -c 'op://almanac-runner/github-pat/credential' <<<"$out" || true)
leaked=$(grep -c "$SECRET" <<<"$out" || true)
check "op-read-fails" "1 none 1 0" "$rc $(marker) $named $leaked"

reset 1
export GIT_RC=1
run_wrapper --when-idle brineworks
check "pull-diverged" "1 none 0 1 0" "$rc $(marker) $(grep -c '^claude -p' "$TMP/calls" || true) $(grep -c 'could not fast-forward' <<<"$out" || true) $(grep -c 'network' <<<"$out" || true)"

# A fetch that fails once, as on 2026-12-07 10:17Z, is retried and the tick goes on.
reset 1
export GIT_FETCH_FAILS=1
run_wrapper --when-idle brineworks
check "fetch-retry-succeeds" "0 marker 2 1 1" "$rc $(marker) $(fetches) $(pulls) $(grep -c 'fetch failed, retrying once: fatal: .*gnutls_handshake' <<<"$out" || true)"

# A fetch that fails twice is a network failure, worded as one, not as a diverged clone.
reset 1
export GIT_FETCH_FAILS=2
run_wrapper --when-idle brineworks
check "fetch-fails-twice" "1 none 2 0 1 0 0" \
  "$rc $(marker) $(fetches) $(pulls) $(grep -c 'network or transport failure, not a diverged clone: fatal: .*gnutls_handshake' <<<"$out" || true) $(grep -c 'could not fast-forward' <<<"$out" || true) $(grep -c '^claude -p' "$TMP/calls" || true)"

reset
run_wrapper https://github.com/technicalpickles/brineworks/issues/1
others=$({ find "$TMP/log" -name '.last-ok-*' 2>/dev/null || true; } | wc -l | tr -d ' ')
check "issue-url" "0 0" "$rc $others"

reset
run_wrapper --when-idle brineworks
check "no-env-file" "0 0 0 marker" "$rc $(called op) $(called git) $(marker)"
check "mac-settings" ".claude/settings.json" "$(cat "$TMP/settings-arg")"

reset
export CLAUDE_LOGGED_IN=false
run_wrapper --when-idle brineworks
check "mac-claude-logged-out" "1 1" "$rc $(grep -c 'claude auth login' <<<"$out" || true)"

reset 1
export CLAUDE_LOGGED_IN=false
run_wrapper --when-idle brineworks
check "runner-claude-logged-out" "1 1 0" \
  "$rc $(grep -c 'claude-setup-token' <<<"$out" || true) $(grep -c 'claude auth login' <<<"$out" || true)"

reset 1
run_wrapper --when-idle brineworks
state_seen=$(sed -n 's/^state=\([^ ]*\) .*/\1/p' "$TMP/claude-env")
gh_seen=$(sed -n 's/.* gh=\([^ ]*\) .*/\1/p' "$TMP/claude-env")
optf_seen=$(sed -n 's/.* optf=\([^ ]*\) .*/\1/p' "$TMP/claude-env")
opsa_seen=$(sed -n 's/.* opsa=//p' "$TMP/claude-env")
leaked=$(grep -c "$SECRET" <<<"$out" || true)
check "runner-ok" "0 marker 3 1 $TMP/state $SECRET unset unset 0" \
  "$rc $(marker) $(called op) $(pulls) $state_seen $gh_seen $optf_seen $opsa_seen $leaked"

# Runner mode hands claude one settings file: the repo's rules plus .claude/runner-settings.json,
# arrays concatenated, so every deny from both files is present.
want_denies=$(jq -s '[.[].permissions.deny[]] | sort' "$repo_root/.claude/settings.json" "$repo_root/.claude/runner-settings.json")
want_allows=$(jq -s '[.[].permissions.allow // [] | .[]] | sort' "$repo_root/.claude/settings.json" "$repo_root/.claude/runner-settings.json")
got_denies=$(jq '.permissions.deny | sort' "$TMP/settings-seen")
got_allows=$(jq '.permissions.allow | sort' "$TMP/settings-seen")
merged=no
[ "$want_denies" = "$got_denies" ] && [ "$want_allows" = "$got_allows" ] && merged=yes
check "runner-settings-merged" "yes no" "$merged $([ "$(cat "$TMP/settings-arg")" = .claude/settings.json ] && echo yes || echo no)"

# A target that looks like a flag is a usage error, not a repo: no run, no marker.
reset
run_wrapper --help
check "flag-as-target" "1 0 1" "$rc $(grep -c '^claude -p' "$TMP/calls" || true) $(grep -c 'usage:' <<<"$out" || true)"
reset
run_wrapper --when-idle --help
check "flag-as-target-when-idle" "1 0" "$rc $(grep -c '^claude -p' "$TMP/calls" || true)"

# A Claude token with a line break in it fails before claude runs, naming the item, not the value.
reset 1
export OP_CLAUDE_VALUE=$'sk-ant-oat01-abc\ndef'
run_wrapper --when-idle brineworks
check "claude-token-mangled" "1 none 0 1 0" \
  "$rc $(marker) $(grep -c '^claude -p' "$TMP/calls" || true) $(grep -c 'claude-setup-token/credential has whitespace' <<<"$out" || true) $(grep -c 'abc' <<<"$out" || true)"

# When the pull brings new commits, the tick starts over on the new copy, once: the new code runs,
# the pull isn't repeated, and the case runs once.
reset 1
copy_repo
export GIT_MOVES=1
rc=0
out=$("$TMP/repo/scripts/farmhand-run" --when-idle brineworks 2>&1) || rc=$?
check "pull-moves-reexecs" "0 marker 1 1 1" \
  "$rc $(marker) $(grep -c 'new wrapper running' <<<"$out" || true) $(pulls) $(grep -c '^claude -p' "$TMP/calls" || true)"
drop_repo

# GitHub App mode. The minter is stubbed in the copied repo: it logs its argument and prints a
# token. A github-app item in the vault switches the tick from the PAT to the minted token.
install_minter() {
  cat >"$TMP/repo/scripts/github-app-token" <<STUB
#!/usr/bin/env bash
printf 'minter %s\n' "\$*" >>"$TMP/calls"
[ "\${MINTER_RC:-0}" = 0 ] || { echo "github-app-token: stub failure" >&2; exit "\$MINTER_RC"; }
echo ghs_minted
STUB
  chmod +x "$TMP/repo/scripts/github-app-token"
}
app_tick() {
  rc=0
  out=$("$TMP/repo/scripts/farmhand-run" "$@" 2>&1) || rc=$?
}
pat_reads() { grep -c 'github-pat' "$TMP/calls" || true; }
claude_runs() { grep -c '^claude -p' "$TMP/calls" || true; }
APP_ITEMS='[{"title":"claude-setup-token"},{"title":"github-app"}]'

reset 1
copy_repo
install_minter
export OP_ITEMS=$APP_ITEMS
app_tick --when-idle brineworks
gh_seen=$(sed -n 's/.* gh=\([^ ]*\) .*/\1/p' "$TMP/claude-env")
opsa_seen=$(sed -n 's/.* opsa=//p' "$TMP/claude-env")
check "app-mode-token" "0 ghs_minted unset 1 0 1 1" \
  "$rc $gh_seen $opsa_seen $(grep -c '^minter brineworks$' "$TMP/calls" || true) $(pat_reads) $(claude_runs) $(grep -c 'github: app token for brineworks' <<<"$out" || true)"
drop_repo

reset 1
copy_repo
install_minter
export OP_ITEMS=$APP_ITEMS
app_tick https://github.com/technicalpickles/pickleclaw/issues/7
check "app-mode-issue-url" "0 1 0 1" \
  "$rc $(grep -c '^minter pickleclaw$' "$TMP/calls" || true) $(pat_reads) $(claude_runs)"
drop_repo

reset 1
copy_repo
install_minter
app_tick --when-idle brineworks
gh_seen=$(sed -n 's/.* gh=\([^ ]*\) .*/\1/p' "$TMP/claude-env")
check "no-app-item-uses-pat" "0 $SECRET 0 1 1" \
  "$rc $gh_seen $(called minter) $(pat_reads) $(grep -c 'github: PAT (no github-app item)' <<<"$out" || true)"
drop_repo

reset 1
copy_repo
install_minter
export OP_LIST_RC=1
app_tick --when-idle brineworks
check "item-list-fails" "1 none 0 0 1" \
  "$rc $(marker) $(claude_runs) $(pat_reads) $(grep -c 'could not list the almanac-runner vault' <<<"$out" || true)"
drop_repo

reset 1
copy_repo
install_minter
export OP_ITEMS=$APP_ITEMS MINTER_RC=1
app_tick --when-idle brineworks
check "minter-fails-no-pat-fallback" "1 none 0 0 1" \
  "$rc $(marker) $(claude_runs) $(pat_reads) $(grep -c 'could not mint a GitHub App token for brineworks' <<<"$out" || true)"
drop_repo

for t in 11111111-2222-3333-4444-555555555555 https://github.com/someone-else/repo/issues/1 owner/repo; do
  reset 1
  copy_repo
  install_minter
  export OP_ITEMS=$APP_ITEMS
  app_tick "$t"
  check "app-mode-bad-target [$t]" "1 0 0 0 1" \
    "$rc $(claude_runs) $(called minter) $(pat_reads) $(grep -c 'GitHub App mode needs a repo or issue URL target' <<<"$out" || true)"
  drop_repo
done

[ "$fails" -eq 0 ] || exit 1
