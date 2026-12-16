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

# Comments, body text, and words that merely contain "auto", are not the key.
root=$(fixture prose "name: x # auto: true is banned
steps:
  - name: automatic
    kind: gate
    gate:
      ask:
        title: 'Merge, auto: no?'
        body: |
          Nothing here is automatic.
          auto: true
      # auto: true would be wrong here
    evidence: gate")
"$here/check-mill-gates" "$root" >/dev/null || fail "a comment, body text or a longer word tripped the check"

# Block style, the way quick-fix writes it.
expect_red block "$clean
    gate2:
      auto: true"
# A policy that is not the literal true, and a false one: both are still the key.
expect_red predicate "$clean
    gate2:
      auto: verdict.decision == approve"
expect_red falsey "$clean
    gate2:
      auto: false"
# Flow style.
expect_red flow 'name: x
steps:
  - {name: m, kind: gate, gate: {ask: {title: Merge?}, auto: true}}'
# Every other way YAML can spell the key.
gate='name: x
steps:
  - kind: gate
    gate:'
expect_red quoted "$gate
      \"auto\": true"
expect_red explicit "$gate
      ? auto
      : true"
expect_red escaped "$gate
      \"\\x61uto\": true"
expect_red tagged "$gate
      !!binary YXV0bw==: true"
expect_red aliased "note: &k auto
$gate
      *k : true"
expect_red merged "defaults: &d {auto: true}
$gate
      <<: *d"
expect_red second-document "$clean
---
auto: true"

# expect_fail NAME ROOT WANT passes when the check refuses ROOT and says WANT.
expect_fail() {
  local out
  if out=$("$here/check-mill-gates" "$2" 2>&1); then
    fail "$1: passed: $out"
  fi
  [[ $out == *"$3"* ]] || fail "$1: expected '$3', got: $out"
}

# A link is refused, whether it is the file or the directory holding it, and even beside a clean one.
auto=$(fixture elsewhere "$gate
      auto: true")
root=$(fixture linked-file "$clean")
mkdir "$root/other"
ln -s "$auto/wf/workflow.yaml" "$root/other/workflow.yaml"
expect_fail linked-file "$root" "other/workflow.yaml: a symlink"
root=$(fixture linked-dir "$clean")
ln -s "$auto/wf" "$root/other"
expect_fail linked-dir "$root" "other: a symlink"

# A workflow without its gate, with a step after it, or with one mill merges on, is refused. So is
# each real workflow with its last step cut off.
no_gate="is not a gate with evidence: gate"
expect_fail no-gate "$(fixture no-gate 'name: x
steps:
  - {name: pr, kind: skill, evidence: url}')" "$no_gate"
expect_fail step-after-the-gate "$(fixture step-after-the-gate "$clean
  - {name: merge, kind: check, evidence: exit}")" 'the last step, "merge", '"$no_gate"
expect_fail gate-mill-merges-on "$(fixture gate-mill-merges-on "${clean/evidence: gate/evidence: status}")" "$no_gate"
expect_fail no-steps "$(fixture no-steps 'name: x')" "no steps, so no gate"
expect_fail gate-in-a-second-document "$(fixture gate-in-a-second-document "name: x
---
$clean")" "no steps, so no gate"
for real in dependency-alerts gated-quick-fix; do
  cut=$(sed '/^  - name: merge-decision$/,$d' "$here/../mill/workflows/$real/workflow.yaml")
  expect_fail "$real-without-its-gate" "$(fixture "$real-cut" "$cut")" "$no_gate"
done

# A file that does not parse is not a pass.
root=$(fixture broken "$clean
   bad: [")
expect_fail broken "$root" "wf/workflow.yaml: yaml:"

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
