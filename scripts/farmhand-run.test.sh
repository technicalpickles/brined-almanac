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
    command -v gh >"$TMP/claude-gh"
    printf '%s\n' "\$PATH" >"$TMP/claude-path"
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
REAL_GIT=$(command -v git)
cat >"$TMP/bin/git" <<STUB
#!/usr/bin/env bash
printf 'git %s\n' "\$*" >>"$TMP/calls"
# reset and clean run for real on a temp repo, and are only logged anywhere else (this checkout).
case "\$3" in reset | clean)
  case "\$2" in "$TMP"/*) exec "$REAL_GIT" "\$@" ;; esac
  exit 0 ;;
esac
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
      export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
      "$REAL_GIT" -C "\$2" -c user.name=t -c user.email=t@t.invalid commit -qam pulled
    fi
    ;;
esac
STUB
# fixture_git runs the real git with no user config, for the temp repos copy_repo makes.
fixture_git() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null "$REAL_GIT" -c user.name=t -c user.email=t@t.invalid "$@"; }
# mise: `which gh` prints the installed binary once `install` has made it. Each call logs its cwd,
# which must never be the checkout: mise reads config files from the directory it runs in.
cat >"$TMP/bin/mise" <<STUB
#!/usr/bin/env bash
printf 'mise %s (cwd %s)\n' "\$*" "\$PWD" >>"$TMP/calls"
gh_bin=$TMP/installs/gh/bin/gh
case "\$1" in
  install)
    mkdir -p "\${gh_bin%/gh}"
    cp "$TMP/bin/gh" "\$gh_bin"
    ;;
  which) [ -x "\$gh_bin" ] && echo "\$gh_bin" || { echo "mise ERROR gh is not installed" >&2; exit 1; } ;;
esac
STUB
# sudo: the firewall check root installs in the VM. It passes unless SUDO_RC says otherwise.
cat >"$TMP/bin/sudo" <<STUB
#!/usr/bin/env bash
printf 'sudo %s\n' "\$*" >>"$TMP/calls"
[ "\${SUDO_RC:-0}" = 0 ] || echo "\${SUDO_SAYS:-not loaded}"
exit "\${SUDO_RC:-0}"
STUB
# The mise shim the VM's env file puts first on PATH; it logs, then runs gh. The run must never reach it.
mkdir -p "$TMP/home/.local/share/mise/shims"
printf '#!/usr/bin/env bash\necho "shim gh $*" >>"%s/calls"\nexec "%s/bin/gh" "$@"\n' "$TMP" "$TMP" >"$TMP/home/.local/share/mise/shims/gh"
chmod +x "$TMP/home/.local/share/mise/shims/gh"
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
  rm -rf "$TMP/log" "$TMP/transcripts" "$TMP/calls" "$TMP/claude-env" "$TMP/env" "$TMP/settings-arg" "$TMP/settings-seen" \
    "$TMP/claude-gh" "$TMP/claude-path" "$TMP/installs" "$HOME/.config/mise"
  mkdir -p "$TMP/transcripts"
  touch "$TMP/calls"
  rm -f "$TMP/head" "$TMP/fetches"
  unset OP_ITEMS OP_LIST_RC MINTER_RC GH_AUTH_RC GH_ISSUES OP_RC GIT_RC GIT_FETCH_FAILS GIT_MOVES OP_CLAUDE_VALUE CLAUDE_IS_ERROR CLAUDE_LOGGED_IN SUDO_RC SUDO_SAYS
  if [ "${1:-0}" = 1 ]; then
    cat >"$TMP/env" <<ENV
BRINED_ALMANAC_STATE=$TMP/state
ALMANAC_BUDGET_TRANSCRIPTS=$TMP/transcripts
ALMANAC_WORK_LOG_DIR=$TMP/log
OP_TOKEN_FILE=$TMP/op-token
PATH="$TMP/home/.local/share/mise/shims:\$PATH"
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
  mkdir -p "$TMP/repo/scripts" "$TMP/repo/.claude" "$TMP/repo/runner"
  cp "$here/farmhand-run" "$here/budget-check" "$TMP/repo/scripts/"
  cp "$repo_root/runner/mise.toml" "$TMP/repo/runner/"
  cp "$repo_root/budget.toml" "$TMP/repo/"
  cp "$repo_root/.claude/settings.json" "$repo_root/.claude/runner-settings.json" "$TMP/repo/.claude/"
  # A git repo, since runner mode resets and cleans it: what a case adds must be committed.
  printf '.scratch/\n__pycache__/\n' >"$TMP/repo/.gitignore"
  fixture_git -C "$TMP/repo" init -q
  commit_repo
  cp "$HOME/.claude.json" "$TMP/claude.json.bak"
  jq --arg d "$(cd "$TMP/repo" && pwd)" '.projects[$d] = {hasTrustDialogAccepted: true}' \
    "$TMP/claude.json.bak" >"$HOME/.claude.json"
}
commit_repo() {
  fixture_git -C "$TMP/repo" add -A
  fixture_git -C "$TMP/repo" commit -qm fixture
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
commit_repo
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

# The VM's firewall comes before everything: no fetch, no credentials, no run. sudo failing for any
# reason (the rules are gone, or runner may not ask) is a refusal.
reset 1
run_wrapper --when-idle brineworks
check "firewall-loaded" "0 marker sudo -n /usr/local/lib/farmhand/firewall-loaded" "$rc $(marker) $(head -n1 "$TMP/calls")"
for says in "not loaded" "sudo: a password is required"; do
  reset 1
  export SUDO_RC=1 SUDO_SAYS=$says
  run_wrapper --when-idle brineworks
  check "firewall-refuses ($says)" "1 none git=0 op=0 claude=0 said=1" \
    "$rc $(marker) git=$(called git) op=$(called op) claude=$(called claude) said=$(grep -c "firewall.*$says" <<<"$out" || true)"
done
reset
export SUDO_RC=1
run_wrapper --when-idle brineworks
check "firewall-not-asked-on-the-mac" "0 marker 0" "$rc $(marker) $(called sudo)"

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
# arrays concatenated, so every deny from both files is present. The file sits next to the run log,
# outside the checkout, and a rule's leading / is relative to the settings file, so each path rule
# is anchored to the checkout with // (measured 2026-12-13: Write(/runner/**) in a settings file
# outside the repo let a write to the repo's runner/ through; the // form denied it).
# rules <deny|allow> [file...]: the rules, sorted, one per line, with a leading / anchored as the
# wrapper should anchor it.
rules() {
  local kind=$1
  shift
  jq -r --arg k "$kind" '.permissions[$k] // [] | .[]' "$@" | sed -E "s#^(Read|Edit|Write)\(/([^/])#\1(/$repo_root/\2#" | sort
}
want_denies=$(rules deny "$repo_root/.claude/settings.json" "$repo_root/.claude/runner-settings.json")
want_allows=$(rules allow "$repo_root/.claude/settings.json" "$repo_root/.claude/runner-settings.json")
got_denies=$(jq -r '.permissions.deny[]' "$TMP/settings-seen" | sort)
got_allows=$(jq -r '.permissions.allow[]' "$TMP/settings-seen" | sort)
merged=no
[ "$want_denies" = "$got_denies" ] && [ "$want_allows" = "$got_allows" ] && merged=yes
check "runner-settings-merged" "yes no" "$merged $([ "$(cat "$TMP/settings-arg")" = .claude/settings.json ] && echo yes || echo no)"
has_deny() { jq --arg r "$1" '.permissions.deny | index($r) != null' "$TMP/settings-seen"; }
relative=$(jq '[.permissions[][] | select(test("^(Read|Edit|Write)\\(/[^/]"))] | length' "$TMP/settings-seen")
check "runner-settings-anchored" "0 true true true" \
  "$relative $(has_deny "Write(/$repo_root/runner/**)") $(has_deny "Edit(/$repo_root/runner/**)") $(has_deny "Write(/$repo_root/scripts/**)")"
# The tick's reset and clean leave .git/ as it is, hooks and config included.
check "runner-settings-deny-git" "true true" \
  "$(has_deny "Write(/$repo_root/.git/**)") $(has_deny "Edit(/$repo_root/.git/**)")"

# The run's gh is the real binary mise installed, not the mise shim: a shim call would load mise
# config. The global mise config is a copy of the checkout's runner/mise.toml, replacing the old
# symlink into the checkout, and mise itself never runs from the checkout.
reset 1
mkdir -p "$HOME/.config/mise"
ln -s "$repo_root/runner/mise.toml" "$HOME/.config/mise/config.toml"
run_wrapper --when-idle brineworks
config_kind=regular
if [ -L "$HOME/.config/mise/config.toml" ]; then config_kind="link"; fi
config_same=differs
cmp -s "$HOME/.config/mise/config.toml" "$repo_root/runner/mise.toml" && config_same=same
shim_on_path=$(grep -c "mise/shims" "$TMP/claude-path" || true)
mise_in_checkout=$(grep '^mise ' "$TMP/calls" | grep -c "(cwd $repo_root" || true)
check "runner-gh-real-binary" "0 $TMP/installs/gh/bin/gh 0 0 regular same 0" \
  "$rc $(cat "$TMP/claude-gh") $shim_on_path $(grep -c '^shim gh' "$TMP/calls" || true) $config_kind $config_same $mise_in_checkout"

# Runner mode puts the checkout back to its commit before anything in it runs: an edit to a tracked
# file, an untracked file and an ignored one are gone, so nothing a run wrote outlives it. .scratch/
# stays: it holds the case files and dry-run output a person reads after the tick.
reset 1
copy_repo
printf '[env]\nPLANTED = "x"\n' >>"$TMP/repo/runner/mise.toml"
mkdir -p "$TMP/repo/docs/.claude/skills/x" "$TMP/repo/__pycache__" "$TMP/repo/.scratch/case"
echo planted >"$TMP/repo/CLAUDE.local.md"
echo planted >"$TMP/repo/docs/.claude/skills/x/SKILL.md"
echo planted >"$TMP/repo/__pycache__/x.pyc"
echo keep >"$TMP/repo/.scratch/case/comment.md"
rc=0
out=$("$TMP/repo/scripts/farmhand-run" --when-idle brineworks 2>&1) || rc=$?
git_verbs=$(grep '^git ' "$TMP/calls" | awk '{print $4}' | head -2 | paste -sd, -)
exists() { if [ -e "$1" ]; then echo present; else echo absent; fi; }
check "runner-resets-checkout" "0 reset,clean 0 absent absent absent present" \
  "$rc $git_verbs $(grep -c PLANTED "$TMP/repo/runner/mise.toml" || true) $(exists "$TMP/repo/CLAUDE.local.md") $(exists "$TMP/repo/docs/.claude") $(exists "$TMP/repo/__pycache__") $(exists "$TMP/repo/.scratch/case/comment.md")"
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
  commit_repo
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
