#!/usr/bin/env bash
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

cat >"$TMP/bin/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" >"$TMP/argv"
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
  rm -f "$TMP/argv"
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

passes "get: plain" 3 get brineworks contents/README.md \
  api --method GET repos/technicalpickles/brineworks/contents/README.md
passes "get: query, jq, paginate, raw" 7 get pickleclaw 'commits?path=a/b.py&since=2026-11-01' --jq '.[].sha' --paginate --raw \
  api --method GET 'repos/technicalpickles/pickleclaw/commits?path=a/b.py&since=2026-11-01' '--jq=.[].sha' --paginate -H 'Accept: application/vnd.github.raw'
passes "comment" 4 comment brineworks 180 "$body" \
  issue comment 180 -R technicalpickles/brineworks --body-file "$body"
passes "comment: relative body path" 4 comment pickleclaw 7 "$co/.scratch/case/../case/comment.md" \
  issue comment 7 -R technicalpickles/pickleclaw --body-file "$body"
passes "create with labels" 6 create pickleclaw 'Fix -X thing' "$body" bug 'almanac follow-up' \
  issue create -R technicalpickles/pickleclaw '--title=Fix -X thing' --body-file "$body" --label=bug '--label=almanac follow-up'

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

exit "$fail"
