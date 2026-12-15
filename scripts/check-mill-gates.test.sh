#!/usr/bin/env bash
set -euo pipefail

# Runs scripts/check-mill-gates on fixture trees: clean ones pass, every spelling of an auto
# policy on a gate fails, and the real mill/workflows tree passes.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# fixture NAME BODY writes $TMP/NAME/wf/workflow.yaml and prints the root.
fixture() {
  mkdir -p "$TMP/$1/wf"
  printf '%s\n' "$2" >"$TMP/$1/wf/workflow.yaml"
  echo "$TMP/$1"
}

expect_red() {
  local name=$1 body=$2 out
  local root
  root=$(fixture "$name" "$body")
  if out=$("$here/check-mill-gates" "$root" 2>&1); then
    fail "$name: passed a workflow with an auto policy: $out"
  fi
  [[ $out == *"wf/workflow.yaml:"* ]] || fail "$name: the hit was not located: $out"
  [[ $out == *"a person decides every mill gate"* ]] || fail "$name: no explanation: $out"
}

clean='name: x
steps:
  - name: merge-decision
    kind: gate
    gate:
      ask:
        title: Merge?
      deny_result: no
    evidence: gate'

root=$(fixture clean "$clean")
"$here/check-mill-gates" "$root" >/dev/null || fail "a gate with no auto key failed"

# Comments, and words that merely contain "auto", are not the key.
root=$(fixture comments "$clean
    # auto: true would be wrong here
  - name: automatic
    kind: check
    check:
      command: [scripts/autofix]
    note: this is not auto-approved")
"$here/check-mill-gates" "$root" >/dev/null || fail "a comment or a longer word tripped the check"

# Block style, the way quick-fix writes it.
expect_red block "$clean
      auto: true"
# A policy that is not the literal true.
expect_red predicate "$clean
      auto: verdict.decision == approve"
# Flow style.
expect_red flow 'name: x
steps:
  - {name: m, kind: gate, gate: {ask: {title: Merge?}, auto: true}}'
# A quoted key.
expect_red quoted "$clean
      \"auto\": true"
# A false value is still the key.
expect_red falsey "$clean
      auto: false"

# No workflows at all is a failure, so the check cannot go quiet by the directory moving.
mkdir -p "$TMP/empty"
if "$here/check-mill-gates" "$TMP/empty" >/dev/null 2>&1; then
  fail "an empty tree passed"
fi
if "$here/check-mill-gates" "$TMP/missing" >/dev/null 2>&1; then
  fail "a missing tree passed"
fi

# The real tree passes.
"$here/check-mill-gates" >/dev/null || fail "mill/workflows has an auto policy"

echo "check-mill-gates: ok"
