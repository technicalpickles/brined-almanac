#!/usr/bin/env bash
# Single quotes on purpose: the backticks below are Markdown.
# shellcheck disable=SC2016
set -euo pipefail

# Runs open-pr on fixture checkouts. curl is a stub that records each verb and the body it was sent.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=$TMP/gitconfig GIT_CONFIG_NOSYSTEM=1
git config --global user.name t
git config --global user.email t@t.invalid
git config --global init.defaultBranch main

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mkdir "$TMP/bin"
cat >"$TMP/bin/curl" <<'STUB'
#!/usr/bin/env bash
verb=${*: -1}
verb=${verb##*/}
echo "$verb" >>"$CALLS"
[[ $verb != forge.pr ]] || cat >"$CALLS.body"
left=$(cat "$CALLS.$verb.failures" 2>/dev/null || echo 0)
if ((left > 0)); then
  echo $((left - 1)) >"$CALLS.$verb.failures"
  echo '{"error": "the forge is away"}'
  exit 22
fi
echo '{"url": "https://example.invalid/pull/1"}'
STUB
printf '#!/bin/sh\n' >"$TMP/bin/sleep"
chmod +x "$TMP/bin/curl" "$TMP/bin/sleep"
export PATH=$TMP/bin:$PATH CALLS=$TMP/calls WORKSPACE_SOCKET=$TMP/socket STEP_TOKEN=token

git init -q "$TMP/origin"
cd "$TMP/origin"
git commit -q --allow-empty -m 'docs: say where the secret lives'
git clone -q "$TMP/origin" "$TMP/work"
cd "$TMP/work"
git commit -q --allow-empty -m 'fix(deps): move minimist to 1.2.8'

good='fix(deps): move minimist to 1.2.8

## Why
GHSA-xvch-5gv4-984h, in `@aws-sdk/client-secrets-manager` too.
## What moved
| "quoted" | back\slash |	tab |
## Left
None.
## Audit
npm only.
## Not tested
Nothing.'

# run WANT_EXIT TEXT writes the file and opens from it. The verbs called are left in $calls.
run() {
  local rc=0
  rm -f "$CALLS"*
  [[ -z ${push_failures:-} ]] || echo "$push_failures" >"$CALLS.git.push.failures"
  [[ -z ${pr_failures:-} ]] || echo "$pr_failures" >"$CALLS.forge.pr.failures"
  printf '%s\n' "$2" >.git/dependency-pr.md
  "$here/open-pr" >"$TMP/stdout" 2>"$TMP/stderr" || rc=$?
  [[ $rc -eq $1 ]] || fail "exit $rc, wanted $1 for: $2: $(cat "$TMP/stderr")"
  calls=''
  [[ ! -e $CALLS ]] || calls=$(tr '\n' ' ' <"$CALLS")
}

# refused WANT TEXT passes when nothing reached the forge and the next prompt says WANT.
refused() {
  run 1 "$2"
  [[ -z $calls ]] || fail "it called $calls for: $2"
  grep -q -- "$1" "$TMP/stderr" || fail "no '$1' in: $(cat "$TMP/stderr")"
}

run 0 "$good"
[[ $calls == 'git.push forge.pr ' ]] || fail "called: $calls"
[[ ! -s $TMP/stdout ]] || fail "wrote to stdout"
perl -MJSON::PP -e '
  local $/; open my $f, "<", shift; my $sent = decode_json(<$f>); my $want = shift;
  $want =~ s/^(.*)\n\n//; my $title = $1;
  die "title: $sent->{title}" unless $sent->{title} eq $title;
  die "body: $sent->{description}" unless $sent->{description} eq $want;
  die "target" unless $sent->{target} eq "";
' "$CALLS.body" "$good" || fail "the pull request is not the file"

# Nothing is pushed until the text passes.
# Built here, so the repository holds nothing that looks like a token.
token=ghp_$(printf 'a1%.0s' {1..18})
for line in 'Alert #13 is a secret alert.' '#13 **Secret** github_pat' 'See /security/secret-scanning/13' \
  'A person has to revoke #13.' 'One leaked credential is left.' '- #13 (github_pat)' "$token"; do
  refused 'at line 13' "$good
$line"
  ! grep -qF -- "$line" "$TMP/stderr" || fail "it repeated: $line"
done
refused 'at line 1' "fix: one secret ${good#*: }"
refused 'is empty' ''
refused 'the first line' "---
$good"
refused 'the first line' "## Why
$good"
refused '## Left' "${good/\#\# Left/}"
rm .git/dependency-pr.md
if "$here/open-pr" 2>"$TMP/stderr"; then fail "no file passed"; fi

# The forge being away is retried here, so the step doesn't go back to a session that can't help.
push_failures=1 pr_failures=2 run 0 "$good"
[[ $calls == 'git.push git.push forge.pr forge.pr forge.pr ' ]] || fail "called: $calls"
push_failures=9 run 1 "$good"
[[ $calls == 'git.push git.push git.push ' ]] || fail "called: $calls"
grep -q 'the forge is away' "$TMP/stderr" || fail "the forge's answer is not in stderr"

# A push publishes the commit messages too. The base's own are already out.
git commit -q --allow-empty -m 'fix(deps): x' -m 'Alert 13 is a secret.'
refused 'commit message' "$good"

# Without a base there is no telling which messages are new.
git remote remove origin
refused 'no base commit' "$good"

echo "open-pr: ok"
