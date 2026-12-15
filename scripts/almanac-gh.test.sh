#!/usr/bin/env bash
# shellcheck disable=SC2016  # bodies hold literal backticks and $
set -euo pipefail

# Runs scripts/almanac-gh from a copy in a temp checkout, with a stub gh on a temp PATH that logs
# its argv one argument per line. Valid calls must reach gh with the exact argv; invalid ones must
# exit 2 without calling gh.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin" "$TMP/co/scripts" "$TMP/co/.scratch/case" "$TMP/outside"
cp "$here/almanac-gh" "$TMP/co/scripts/almanac-gh"
co=$(cd "$TMP/co" && pwd -P)
wrapper=$co/scripts/almanac-gh

# A body read from stdin (--body-file -) is kept in $TMP/stdin.
cat >"$TMP/bin/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" >"$TMP/argv"
for a in "\$@"; do [ "\$a" = - ] && cat >"$TMP/stdin"; done
exit 0
STUB
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

echo body >"$co/.scratch/case/comment.md"
echo secret >"$TMP/outside/op-token"
ln -s "$TMP/outside/op-token" "$co/.scratch/case/link.md"
mkdir -p "$co/.scratch/case/dir.md"

fail=0
# Runs the wrapper and checks gh got exactly the expected argv (one per remaining arg).
passes() {
  local desc=$1 n=$2
  shift 2
  rm -f "$TMP/argv" "$TMP/stdin"
  if ! "$wrapper" "${@:1:n}" 2>"$TMP/err"; then
    echo "FAIL $desc: exited non-zero: $(cat "$TMP/err")"
    fail=1
    return
  fi
  if [[ "$(cat "$TMP/argv")" == "$(printf '%s\n' "${@:n+1}")" ]]; then
    echo "ok   $desc"
  else
    echo "FAIL $desc: gh got:"
    cat "$TMP/argv"
    fail=1
  fi
}
rejects() {
  local desc=$1 rc=0
  shift
  rm -f "$TMP/argv"
  "$wrapper" "$@" 2>"$TMP/err" || rc=$?
  if [[ $rc -eq 2 && ! -e $TMP/argv && -s $TMP/err ]]; then
    echo "ok   $desc"
  else
    echo "FAIL $desc: rc=$rc, gh called: $([[ -e $TMP/argv ]] && echo yes || echo no)"
    fail=1
  fi
}

body=$co/.scratch/case/comment.md

check_stdin() {
  if [[ "$(cat "$TMP/stdin" 2>/dev/null)" == "$2" ]]; then
    echo "ok   $1"
  else
    echo "FAIL $1: gh read:"
    cat "$TMP/stdin" 2>/dev/null || true
    fail=1
  fi
}

# case_body <file> <close-map lines...>: a proof comment ending in an almanac-case block.
case_body() {
  local f=$1
  shift
  {
    printf 'Proof.\n\n```yaml\n# almanac-case\ndate: 2026-12-13\nclose:\n'
    printf '%s\n' "$@"
    printf 'prs: []\n```\n'
  } >"$f"
}

passes "get: plain" 3 get brineworks contents/README.md \
  api --method GET repos/technicalpickles/brineworks/contents/README.md
passes "get: query, jq, paginate, raw" 7 get pickleclaw 'commits?path=a/b.py&since=2026-11-01' --jq '.[].sha' --paginate --raw \
  api --method GET 'repos/technicalpickles/pickleclaw/commits?path=a/b.py&since=2026-11-01' '--jq=.[].sha' --paginate -H 'Accept: application/vnd.github.raw'
passes "comment" 4 comment brineworks 180 "$body" \
  issue comment 180 -R technicalpickles/brineworks --body-file -
check_stdin "comment: body without a case block goes as written" "$(cat "$body")"
passes "comment: relative body path" 4 comment pickleclaw 7 "$co/.scratch/case/../case/comment.md" \
  issue comment 7 -R technicalpickles/pickleclaw --body-file -
passes "create with labels" 6 create pickleclaw 'Fix -X thing' "$body" bug 'almanac follow-up' \
  issue create -R technicalpickles/pickleclaw '--title=Fix -X thing' --body-file "$body" --label=bug '--label=almanac follow-up'

passes "issue-list: queue" 10 issue-list brineworks --label almanac --state open --json number,title,body --jq '.[].number' \
  issue list -R technicalpickles/brineworks --label=almanac --state=open --json=number,title,body '--jq=.[].number'
passes "issue-list: search, limit" 8 issue-list pickleclaw --state closed --search 'tool_describe in:body' --limit 50 \
  issue list -R technicalpickles/pickleclaw --state=closed '--search=tool_describe in:body' --limit=50
passes "issue-view: comments" 4 issue-view brineworks 174 --comments \
  issue view 174 -R technicalpickles/brineworks --comments
passes "issue-view: json, jq" 7 issue-view pickleclaw 7 --json comments --jq '.comments | length' \
  issue view 7 -R technicalpickles/pickleclaw --json=comments '--jq=.comments | length'
passes "pr-list: merged search" 8 pr-list brineworks --state merged --search tasks_list --json number,mergedAt \
  pr list -R technicalpickles/brineworks --state=merged --search=tasks_list --json=number,mergedAt
passes "pr-view: json" 5 pr-view pickleclaw 42 --json mergedAt,mergeCommit \
  pr view 42 -R technicalpickles/pickleclaw --json=mergedAt,mergeCommit
passes "search-code: query, jq" 7 search-code pickleclaw 'tool_describe' --json path --jq '.[].path' \
  search code -R technicalpickles/pickleclaw --json=path '--jq=.[].path' -- tool_describe
passes "search-code: leading dash query" 3 search-code brineworks '-X POST' \
  search code -R technicalpickles/brineworks -- '-X POST'

rejects "no args"
rejects "unknown subcommand" close brineworks 180
rejects "get: wrong repo" get brined-almanac contents/README.md
rejects "get: repo lookalike" get brineworks-other contents/README.md
rejects "get: dotdot path" get brineworks ../../user
rejects "get: dotdot mid-path" get brineworks contents/../../../orgs
rejects "get: leading slash" get brineworks /user
rejects "get: whitespace" get brineworks 'issues -X'
rejects "get: stacked flag in path" get brineworks 'issues/180 -iXPATCH'
rejects "get: method option" get brineworks issues/180 --method POST
rejects "get: field option" get brineworks issues/180 -f state=closed
# shellcheck disable=SC2016  # the literal $ENV is the point
rejects "get: jq reading env" get brineworks issues/180 --jq '$ENV.GH_TOKEN'
rejects "get: jq env builtin" get brineworks issues/180 --jq 'env'
rejects "issue-list: wrong repo" issue-list brined-almanac --state open
rejects "issue-list: owner/repo" issue-list technicalpickles/brineworks
# shellcheck disable=SC2016  # the literal $ENV is the point
rejects "issue-list: jq reading env" issue-list brineworks --json number --jq '$ENV.GH_TOKEN'
rejects "issue-list: jq env builtin" issue-list brineworks --json number --jq 'env | .GH_TOKEN'
rejects "issue-list: template" issue-list brineworks --json number --template '{{.}}'
rejects "issue-list: short jq" issue-list brineworks --json number -q .
rejects "issue-list: repo flag" issue-list brineworks -R technicalpickles/other
rejects "issue-list: bad state" issue-list brineworks --state merged
rejects "issue-list: bad json fields" issue-list brineworks --json 'number --jq=env'
rejects "issue-list: search widens repo" issue-list brineworks --search 'repo:technicalpickles/other x'
rejects "issue-list: search org" issue-list brineworks --search 'org:someone x'
rejects "issue-list: non-digit limit" issue-list brineworks --limit 10x
rejects "issue-list: missing value" issue-list brineworks --json
rejects "issue-view: wrong repo" issue-view other 174
rejects "issue-view: url as number" issue-view brineworks https://github.com/x/y/issues/1
rejects "issue-view: web flag" issue-view brineworks 174 --web
# shellcheck disable=SC2016
rejects "issue-view: jq reading env" issue-view brineworks 174 --json body --jq '$ENV'
rejects "pr-list: wrong repo" pr-list pickleclaw-fork --state merged
rejects "pr-list: unknown flag" pr-list brineworks --author someone
rejects "pr-view: wrong repo" pr-view other 1
rejects "pr-view: non-digit number" pr-view brineworks main
rejects "pr-view: jq env" pr-view brineworks 1 --json body --jq 'env'
rejects "pr-view: template" pr-view brineworks 1 --template x
rejects "search-code: wrong repo" search-code other 'q'
rejects "search-code: repo qualifier" search-code brineworks 'q repo:technicalpickles/other'
rejects "search-code: user qualifier" search-code brineworks 'q user:someone'
rejects "search-code: owner flag" search-code brineworks q --owner technicalpickles
# shellcheck disable=SC2016
rejects "search-code: jq env" search-code brineworks q --json path --jq '$ENV.CLAUDE_CODE_OAUTH_TOKEN'
rejects "search-code: empty query" search-code brineworks ''
rejects "comment: wrong repo" comment other/repo 180 "$body"
rejects "comment: non-digit number" comment brineworks 18a "$body"
rejects "comment: url as number" comment brineworks https://github.com/x/y/issues/1 "$body"
rejects "comment: body outside .scratch" comment brineworks 180 "$TMP/outside/op-token"
rejects "comment: body via dotdot" comment brineworks 180 "$co/.scratch/../../outside/op-token"
rejects "comment: body via symlink" comment brineworks 180 "$co/.scratch/case/link.md"
rejects "comment: body is a directory" comment brineworks 180 "$co/.scratch/case/dir.md"
rejects "comment: missing body" comment brineworks 180 "$co/.scratch/case/nope.md"
rejects "comment: extra args" comment brineworks 180 "$body" -R other/repo
rejects "create: wrong repo" create other 'title' "$body"
rejects "create: body outside .scratch" create brineworks 'title' "$TMP/outside/op-token"
rejects "create: label with bad char" create brineworks 'title' "$body" 'x;y'
rejects "create: empty title" create brineworks '' "$body"
# A run must not file a report into its own queue.
rejects "create: almanac label" create brineworks 'title' "$body" bug almanac
rejects "create: almanac label, other case" create brineworks 'title' "$body" ALMANAC
rejects "create: almanac label, padded" create brineworks 'title' "$body" ' almanac '

# An image would make GitHub fetch an address the run chose.
media=$co/.scratch/case/media.md
while IFS= read -r line; do
  printf 'The cause is in the parser.\n\n%s\n' "$line" >"$media"
  rejects "comment: media refused: $line" comment brineworks 180 "$media"
  rejects "create: media refused: $line" create brineworks "a title" "$media"
done <<'BODIES'
![x](https://example.com/a.png?d=1)
text ![x][ref] text
> - ![](//example.com/a)
`![x](https://example.com/a.png)`
<img src="https://example.com/a">
text <IMG src=x>
<picture><source srcset="https://example.com/a">
<video src="https://example.com/a"></video>
BODIES
printf 'caf\xe9 \x00 ![x](https://example.com/a)\n' >"$media"
rejects "comment: media refused after bytes that are not UTF-8" comment brineworks 180 "$media"
printf 'A link [x](https://github.com/o/r), `Vec<String>`, hold until <slug#N>, wow! [really]\n' >"$media"
passes "comment: links, generics and brackets are fine" 4 comment brineworks 180 "$media" \
  issue comment 180 -R technicalpickles/brineworks --body-file -

# A comment goes as written. Nothing in it is parsed for commands, so there is no body to refuse
# and no section to append (scripts/almanac-close reads the close map instead).
case_body "$co/.scratch/case/fixed.md" '  82: completed' '  83: hold until brined-almanac#57'
passes "comment: a case block goes as written" 4 comment brineworks 82 "$co/.scratch/case/fixed.md" \
  issue comment 82 -R technicalpickles/brineworks --body-file -
check_stdin "comment: case block body unchanged, no generated section" "$(cat "$co/.scratch/case/fixed.md")"
printf 'Run:\n\n    gh issue close 82\n\n```bash\nls\n```\n' >"$co/.scratch/case/shell.md"
passes "comment: shell-looking text is not this script's business" 4 comment brineworks 82 "$co/.scratch/case/shell.md" \
  issue comment 82 -R technicalpickles/brineworks --body-file -
check_stdin "comment: shell-looking body unchanged" "$(cat "$co/.scratch/case/shell.md")"
passes "create: a body with a shell block still files" 4 create brineworks 'title' "$co/.scratch/case/shell.md" \
  issue create -R technicalpickles/brineworks --title=title --body-file "$co/.scratch/case/shell.md"

# check-body makes comment's checks and calls nothing: scripts/farmhand-skift.sh posts the body itself.
rm -f "$TMP/argv"
if "$wrapper" check-body "$body" && [[ ! -e $TMP/argv ]]; then echo "ok   check-body: a plain body"; else
  echo "FAIL check-body: a plain body"
  fail=1
fi
printf '![x](https://example.com/a)\n' >"$media"
rejects "check-body: media refused" check-body "$media"
rejects "check-body: body outside .scratch" check-body "$TMP/outside/op-token"
rejects "check-body: body via symlink" check-body "$co/.scratch/case/link.md"
rejects "check-body: missing body" check-body "$co/.scratch/case/nope.md"
rejects "check-body: extra args" check-body "$body" "$body"

exit "$fail"
