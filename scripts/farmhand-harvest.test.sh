#!/usr/bin/env bash
set -euo pipefail

# Exercises scripts/farmhand-harvest --dry-run against the synthetic comments and summaries in
# tests/fixtures/farmhand-harvest. A fake gh on PATH fails the test if the script reaches for it.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fx=$here/../tests/fixtures/farmhand-harvest
harvest=$here/farmhand-harvest
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
printf '#!/usr/bin/env bash\necho "gh called: $*" >&2\nexit 99\n' >"$TMP/bin/gh"
chmod +x "$TMP/bin/gh"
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

out=$TMP/out
stdout=$("$harvest" --dry-run --out "$out" \
  --case "$fx/brineworks-comment.json" "$fx/summary-subagent.json" \
  --case "$fx/pickleclaw-comment.json" "$fx/summary-claude-p.json" \
  --case "$fx/brineworks-second-comment.json" "$fx/summary-claude-p.json")

for f in brineworks/2026-11-12-widget-list brineworks/2026-11-12-widget-list-wrong-param-names pickleclaw/2026-11-12-web-search; do
  repo=${f%%/*}
  name=${f#*/}
  got=0
  diff -u "$fx/expected/$f.md" "$out/$repo/docs/almanac/cases/$name.md" || got=1
  check "record $f matches" 0 "$got"
done
check "no other files written" 3 "$(find "$out" -type f | wc -l | tr -d ' ')"
check "one PR per repo" 2 "$(grep -c '^would open a PR' <<<"$stdout")"
check "brineworks PR lists both records" 1 "$(grep -c 'Add 2 almanac case records' <<<"$stdout")"
check "says nothing was pushed" 1 "$(grep -c 'nothing pushed, no PR opened' <<<"$stdout")"
check "worker filled from the summary" 1 "$(grep -c '^  tokens: 140283$' "$out/brineworks/docs/almanac/cases/2026-11-12-widget-list.md")"
check "worker block replaces the flow form" 0 "$(grep -c 'worker: {' "$out/brineworks/docs/almanac/cases/2026-11-12-widget-list.md")"

reject() {
  local name=$1 comment=$2 want=$3 rc=0 err
  rm -rf "$TMP/bad"
  err=$("$harvest" --dry-run --out "$TMP/bad" --case "$fx/$comment" "$fx/summary-subagent.json" 2>&1 >/dev/null) || rc=$?
  check "$name exits 1" 1 "$rc"
  check "$name says why" 1 "$(grep -c -- "$want" <<<"$err")"
  check "$name writes nothing" 0 "$(find "$TMP/bad" -type f 2>/dev/null | wc -l | tr -d ' ')"
}
reject "comment without a block" no-block-comment.json "no fenced yaml block"
reject "repo outside the allowlist" bad-repo-comment.json "is not one of brineworks, pickleclaw"
reject "block missing a key" missing-key-comment.json "missing keys: cause"

rc=0
"$harvest" --dry-run --out "$TMP/bad2" \
  --case "$fx/brineworks-comment.json" "$fx/summary-subagent.json" \
  --case "$fx/no-block-comment.json" "$fx/summary-subagent.json" >/dev/null 2>&1 || rc=$?
check "one bad case fails the batch" 1 "$rc"
check "and nothing is written for the good one" 0 "$(find "$TMP/bad2" -type f 2>/dev/null | wc -l | tr -d ' ')"

# A block copied from the SKILL.md template keeps its '# ...' comments; they go, and a '#' inside
# a quoted value stays.
"$harvest" --dry-run --out "$TMP/tmpl" --case "$fx/template-comment.json" "$fx/summary-subagent.json" >/dev/null || true
got=0
diff -u "$fx/expected/pickleclaw/2026-11-11-edit.md" "$TMP/tmpl/pickleclaw/docs/almanac/cases/2026-11-11-edit.md" || got=1
check "template block with comments parses" 0 "$got"

# One comment, one block per record.
"$harvest" --dry-run --out "$TMP/multi" --case "$fx/multi-block-comment.json" "$fx/summary-claude-p.json" >/dev/null || true
cases=$TMP/multi/brineworks/docs/almanac/cases
check "each block is a record" "2026-11-13-widget-get-missing-index.md 2026-11-13-widget-get.md" "$(find "$cases" -type f -exec basename {} \; 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//')"
check "first block keeps the plain name" 1 "$(grep -c '^cause: stale-cache$' "$cases/2026-11-13-widget-get.md")"
check "records leave the other block out of the body" 0 "$(grep -c 'almanac-case\|^```' "$cases/2026-11-13-widget-get.md")"
reject "a yaml list block" list-block-comment.json "one almanac-case block per record"

# Publishing, against local bare repos. The fake gh clones from them, lists open PRs from a state
# directory, and records each PR it is asked to open.
pub=$TMP/pub
mkdir -p "$pub/remotes" "$pub/prs" "$pub/bin"
cat >"$pub/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >>"$PUB/gh.log"
case "$1 $2" in
  "repo clone") git clone -q --depth 1 "file://$PUB/remotes/${3#*/}.git" "$4" ;;
  "pr list") f="$PUB/prs/${4#*/}__$6"; [ ! -f "$f" ] || cat "$f" ;;
  "pr create")  # pr create -R OWNER/REPO --head BRANCH ...
    f="$PUB/prs/${4#*/}__$6"
    [ ! -f "$f" ] || { echo "a pull request for branch $6 already exists" >&2; exit 1; }
    echo "https://github.com/$4/pull/$RANDOM" | tee "$f" ;;
  *) echo "fake gh: unexpected $*" >&2; exit 98 ;;
esac
GH
chmod +x "$pub/bin/gh"
cat >"$pub/gitconfig" <<'CFG'
[user]
  name = harvest test
  email = harvest-test@example.invalid
[commit]
  gpgsign = false
[init]
  defaultBranch = main
CFG
export PUB=$pub GIT_CONFIG_GLOBAL=$pub/gitconfig GIT_CONFIG_NOSYSTEM=1
today=almanac-cases-$(date -u +%Y-%m-%d)

seed() {  # seed REPO [PATH SOURCE]...: a bare remote whose main holds the given files
  local repo=$1 work=$pub/seed-$1
  shift
  git init -q "$work"
  while [ $# -gt 0 ]; do
    mkdir -p "$work/$(dirname "$1")"
    cp "$2" "$work/$1"
    shift 2
  done
  git -C "$work" commit -q --allow-empty -m seed
  git -C "$work" add -A && git -C "$work" commit -q --allow-empty -m files
  git clone -q --bare "$work" "$pub/remotes/$repo.git"
}
case_file() { git -C "$pub/remotes/$1.git" show "$2:docs/almanac/cases/$3" 2>/dev/null; }

# brineworks already holds the widget_list record from this exact comment. pickleclaw holds a
# different web_search case at the name this run wants, and a stale branch from earlier today.
seed brineworks docs/almanac/cases/2026-11-12-widget-list.md "$fx/expected/brineworks/2026-11-12-widget-list.md"
other=$TMP/other-web-search.md
sed 's/1000000003/1000000099/; s/^cause: provider-quota$/cause: provider-outage/' \
  "$fx/expected/pickleclaw/2026-11-12-web-search.md" >"$other"
seed pickleclaw docs/almanac/cases/2026-11-12-web-search.md "$other"
git -C "$pub/remotes/pickleclaw.git" branch "$today" main

publish() { PATH="$pub/bin:$PATH" "$harvest" "$@" 2>&1; }
rc=0
log=$(publish \
  --case "$fx/brineworks-comment.json" "$fx/summary-subagent.json" \
  --case "$fx/brineworks-second-comment.json" "$fx/summary-claude-p.json" \
  --case "$fx/pickleclaw-comment.json" "$fx/summary-claude-p.json") || rc=$?
check "publish exits 0" 0 "$rc"
check "no traceback" 0 "$(grep -c Traceback <<<"$log")"
check "an already harvested record is skipped" 1 "$(grep -c 'already in docs/almanac/cases/2026-11-12-widget-list.md' <<<"$log")"
check "brineworks gets the other record" 1 \
  "$(case_file brineworks "$today" 2026-11-12-widget-list-wrong-param-names.md | grep -c '^cause: wrong-param-names$')"
check "brineworks branch does not rewrite the existing record" "" \
  "$(git -C "$pub/remotes/brineworks.git" diff main "$today" -- docs/almanac/cases/2026-11-12-widget-list.md)"
check "a taken name gets the cause suffix" 1 \
  "$(case_file pickleclaw "$today-2" 2026-11-12-web-search-provider-quota.md | grep -c '^cause: provider-quota$')"
check "the other case is left alone" 1 \
  "$(case_file pickleclaw "$today-2" 2026-11-12-web-search.md | grep -c '^cause: provider-outage$')"
check "a branch with no open PR is not reused" "no yes" \
  "$([ -f "$pub/prs/pickleclaw__$today" ] && echo yes || echo no) $([ -f "$pub/prs/pickleclaw__$today-2" ] && echo yes || echo no)"
check "one PR per repo" 2 "$(grep -c '^pr create' "$pub/gh.log")"

# Same day, one new record: it lands on the open PR's branch instead of a new PR.
rc=0
log=$(publish --case "$fx/multi-block-comment.json" "$fx/summary-claude-p.json") || rc=$?
check "rerun exits 0" 0 "$rc"
check "rerun adds to the open PR's branch" 1 "$(case_file brineworks "$today" 2026-11-13-widget-get-missing-index.md | grep -c '^cause: missing-index$')"
check "rerun opens no PR" 2 "$(grep -c '^pr create' "$pub/gh.log")"
check "rerun names the PR it updated" 1 "$(grep -c "pushed to $(cat "$pub/prs/brineworks__$today")" <<<"$log")"

# The same cases again: nothing to write, nothing pushed.
before=$(git -C "$pub/remotes/brineworks.git" rev-parse "$today")
rc=0
log=$(publish --case "$fx/multi-block-comment.json" "$fx/summary-claude-p.json") || rc=$?
check "repeat exits 0" 0 "$rc"
check "repeat pushes nothing" "$before" "$(git -C "$pub/remotes/brineworks.git" rev-parse "$today")"
check "repeat says so" 1 "$(grep -c 'brineworks: nothing new' <<<"$log")"

# A repo that fails doesn't stop the next one, and the run exits 1.
rm -rf "$pub/remotes/pickleclaw.git"
rc=0
log=$(publish \
  --case "$fx/pickleclaw-comment.json" "$fx/summary-claude-p.json" \
  --case "$fx/brineworks-comment.json" "$fx/summary-subagent.json") || rc=$?
check "a failed repo exits 1" 1 "$rc"
check "a failed repo is reported, not a traceback" "0 1" \
  "$(grep -c Traceback <<<"$log") $(grep -c '^farmhand-harvest: pickleclaw: gh repo clone failed' <<<"$log")"
check "the next repo still runs" 1 "$(grep -c '^brineworks: nothing new to write' <<<"$log")"

if [ "$fails" -gt 0 ]; then
  echo "$fails failure(s)"
  exit 1
fi
