#!/usr/bin/env bash
set -euo pipefail

# Runs scripts/check-alert-fixes against small hand-made checkouts. Nothing here names a real
# repository; every package and advisory id is invented.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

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

co="$TMP/co"
mkdir -p "$co"

# alert N SEVERITY PACKAGE MANIFEST GHSA FIX: one alert line in the workflow's format.
alert() {
  local fix="fixed in $6"
  [ "$6" = none ] && fix="no fix yet"
  echo "#$1 $2 $3 ($4) $5, $fix, 12 days, https://example.test/alerts/$1"
}

# verdicts FILE: "status status ..." in input order, or "rc=N" when the script fails to run.
run() {
  rc=0
  "$here/check-alert-fixes" --checkout "$co" --json "$@" >"$TMP/out.json" 2>"$TMP/err" || rc=$?
}
statuses() { jq -r '[.alerts[].status] | join(" ")' "$TMP/out.json"; }

# --- npm: nested copies, scoped names, aliases, workspaces, prereleases -----------------------
cat >"$co/package-lock.json" <<'JSON'
{
  "name": "demo", "lockfileVersion": 3,
  "packages": {
    "": { "name": "demo", "workspaces": ["packages/*"] },
    "node_modules/shared": { "version": "3.1.5" },
    "node_modules/a/node_modules/shared": { "version": "3.0.4" },
    "node_modules/b/node_modules/shared": { "version": "3.1.9" },
    "node_modules/old": { "version": "1.9.0" },
    "node_modules/@scope/widget": { "version": "2.4.0" },
    "node_modules/mm": { "version": "5.1.8" },
    "node_modules/mm-legacy": { "name": "mm", "version": "3.1.2" },
    "node_modules/pre": { "version": "2.0.0-rc.1" },
    "node_modules/fixedpre": { "version": "2.0.0-rc.3" },
    "node_modules/linked": { "resolved": "packages/linked", "link": true },
    "packages/linked": { "name": "linked", "version": "0.0.1" },
    "node_modules/calver": { "version": "0.2.1" },
    "node_modules/gitdep": { "version": "1.0.0", "resolved": "git+ssh://example.test/x.git#abc" }
  }
}
JSON

alerts="$TMP/alerts.txt"
{
  alert 1 high shared package-lock.json GHSA-aaaa-aaaa-aaaa 3.1.3
  alert 2 high shared package-lock.json GHSA-aaaa-aaaa-aaab 3.1.6
  alert 3 high gone-pkg package-lock.json GHSA-aaaa-aaaa-aaac 1.0.0
  alert 4 high @scope/widget package-lock.json GHSA-aaaa-aaaa-aaad 2.4.0
  alert 5 high @scope/widget package-lock.json GHSA-aaaa-aaaa-aaae 2.4.1
} >"$alerts"
run "$alerts"
check "npm-verdicts" "still_vulnerable still_vulnerable gone fixed still_vulnerable" "$(statuses)"
check "npm-exit-vulnerable" "1" "$rc"
# 3.0.4 is below the 3.1.3 fix, though two other copies are fine: every copy counts.
check "nested-copies-all-count" "3.0.4" "$(jq -r '[.alerts[0].resolved[] | select(.verdict=="vulnerable") | .version] | join(" ")' "$TMP/out.json")"
check "nested-copy-path-reported" "node_modules/a/node_modules/shared" "$(jq -r '.alerts[0].resolved[] | select(.verdict=="vulnerable") | .where[0]' "$TMP/out.json")"
check "every-copy-below-stated-fix" "3.0.4 3.1.5" "$(jq -r '[.alerts[1].resolved[] | select(.verdict=="vulnerable") | .version] | join(" ")' "$TMP/out.json")"

# A fix equal to the lowest resolved copy leaves nothing below it for that copy.
{
  alert 1 high shared package-lock.json GHSA-aaaa-aaaa-aaaa 3.0.4
} >"$alerts"
run "$alerts"
check "equal-to-fix-is-fixed" "fixed 0" "$(statuses) $rc"

# Several distinct versions: every one that is too old is listed.
cat >"$co/package-lock.json.multi" <<'JSON'
{ "lockfileVersion": 3, "packages": {
  "": {},
  "node_modules/z": { "version": "1.2.0" },
  "node_modules/a/node_modules/z": { "version": "1.3.0" },
  "node_modules/b/node_modules/z": { "version": "1.9.0" } } }
JSON
mkdir -p "$co/multi"
mv "$co/package-lock.json.multi" "$co/multi/package-lock.json"
alert 1 high z multi/package-lock.json GHSA-bbbb-bbbb-bbbb 1.5.0 >"$alerts"
run "$alerts"
check "every-old-version-listed" "1.2.0 1.3.0" "$(jq -r '[.alerts[0].resolved[] | select(.verdict=="vulnerable") | .version] | join(" ")' "$TMP/out.json")"

# Alias: the lockfile key differs from the real package name; the real name is what counts.
alert 1 high mm package-lock.json GHSA-cccc-cccc-cccc 5.1.7 >"$alerts"
run "$alerts"
# mm resolves at 5.1.8 and, through an alias, at 3.1.2 (a lower line with no fix named).
check "alias-counted-and-lower-line-not-passed" "cannot_tell 2" "$(statuses) $rc"
check "lower-line-explains-itself" "1" "$(jq -r '[.alerts[0].resolved[] | select(.verdict=="uncertain") | .note | select(test("lower release line"))] | length' "$TMP/out.json")"
check "alias-noted" "1" "$(jq -r '[.alerts[0].resolved[] | select(.version=="3.1.2") | .note | select(test("installed as mm-legacy"))] | length' "$TMP/out.json")"

# A sibling alert for the same advisory names the 3.x fix, so 3.1.2 is judged against it.
{
  alert 1 high mm package-lock.json GHSA-cccc-cccc-cccc 5.1.7
  alert 2 high mm package-lock.json GHSA-cccc-cccc-cccc 3.1.3
} >"$alerts"
run "$alerts"
check "sibling-fix-judges-lower-line" "still_vulnerable still_vulnerable 1" "$(statuses) $rc"
{
  alert 1 high mm package-lock.json GHSA-cccc-cccc-cccc 5.1.7
  alert 2 high mm package-lock.json GHSA-cccc-cccc-cccc 3.1.2
} >"$alerts"
run "$alerts"
check "sibling-fix-met" "fixed fixed 0" "$(statuses) $rc"

# Prereleases compare by semver, not by string.
{
  alert 1 high pre package-lock.json GHSA-dddd-dddd-dddd 2.0.0
  alert 2 high fixedpre package-lock.json GHSA-dddd-dddd-ddde 2.0.0-rc.3
  alert 3 high fixedpre package-lock.json GHSA-dddd-dddd-dddf 2.0.0-rc.10
} >"$alerts"
run "$alerts"
check "prerelease-order" "still_vulnerable fixed still_vulnerable" "$(statuses)"

# Numeric order: 1.9.0 is below 1.10.0 although "1.9.0" > "1.10.0" as strings.
alert 1 high old package-lock.json GHSA-eeee-eeee-eeee 1.10.0 >"$alerts"
run "$alerts"
check "numeric-not-string-order" "still_vulnerable" "$(statuses)"

# 0.x lines are separate: 0.2.1 against a 0.3.0 fix is a lower line, not a plain fail.
alert 1 high calver package-lock.json GHSA-ffff-ffff-ffff 0.3.0 >"$alerts"
run "$alerts"
check "zero-x-lower-line" "cannot_tell" "$(statuses)"

# Workspace link entries are local, so they are never judged as the registry package.
alert 1 high linked package-lock.json GHSA-gggg-gggg-gggg 9.9.9 >"$alerts"
run "$alerts"
check "workspace-only-is-cannot-tell" "cannot_tell 2" "$(statuses) $rc"

# Git sources below the fix are not judged by version.
alert 1 high gitdep package-lock.json GHSA-hhhh-hhhh-hhhh 1.2.0 >"$alerts"
run "$alerts"
check "git-source-below-fix" "cannot_tell" "$(statuses)"

# No fixed version: cannot tell if present, gone if the package is gone.
{
  alert 1 high old package-lock.json GHSA-iiii-iiii-iiii none
  alert 2 high gone-pkg package-lock.json GHSA-iiii-iiii-iiij none
} >"$alerts"
run "$alerts"
check "no-fix-line" "cannot_tell gone 2" "$(statuses) $rc"

# --- everything that is not a pass ------------------------------------------------------------
{
  alert 1 high old package-lock.json GHSA-jjjj-jjjj-jjjj 1.0.0
  alert 2 high old gone/package-lock.json GHSA-jjjj-jjjj-jjjk 1.0.0
  alert 3 high old yarn.lock GHSA-jjjj-jjjj-jjjl 1.0.0
  alert 4 high old ../package-lock.json GHSA-jjjj-jjjj-jjjm 1.0.0
  alert 5 high old /etc/hosts GHSA-jjjj-jjjj-jjjn 1.0.0
  echo "this line is not an alert"
  echo "#9 secret slack_token, 3 days, https://example.test/s/9"
} >"$alerts"
run "$alerts"
check "non-passes" "fixed cannot_tell cannot_tell cannot_tell cannot_tell cannot_tell cannot_tell 2" "$(statuses) $rc"
check "missing-file-reason" "gone/package-lock.json is not in the checkout (deleted or moved?)" "$(jq -r '.alerts[1].reason' "$TMP/out.json")"
check "unsupported-reason" "1" "$(jq -r '.alerts[2].reason | select(startswith("unsupported lockfile type")) | 1' "$TMP/out.json")"
check "escape-reason" "2" "$(jq -r '[.alerts[3,4].reason | select(test("outside the checkout"))] | length' "$TMP/out.json")"

printf '' >"$alerts"
run "$alerts"
check "no-alert-lines-is-not-a-pass" "2" "$rc"
printf '#1 high old (package-lock.json) GHSA-x-y-z, fixed in nonsense, 1 days, u\n' >"$alerts"
run "$alerts"
check "unusable-fix-version" "cannot_tell" "$(statuses)"

# Broken lockfiles are cannot tell, not a crash and not a pass.
mkdir -p "$co/broken"
echo '{ nope' >"$co/broken/package-lock.json"
echo 'not = [toml' >"$co/broken/Cargo.lock"
{
  alert 1 high x broken/package-lock.json GHSA-kkkk-kkkk-kkkk 1.0.0
  alert 2 high x broken/Cargo.lock GHSA-kkkk-kkkk-kkkl 1.0.0
} >"$alerts"
run "$alerts"
check "broken-lockfiles" "cannot_tell cannot_tell 2" "$(statuses) $rc"

# --- input shapes ----------------------------------------------------------------------------
{
  echo '```text'
  echo '[2026-11-09T13:42:31Z] almanac run-1:0'
  alert 1 high old package-lock.json GHSA-llll-llll-llll 1.0.0
  echo
  echo '```'
} >"$alerts"
run "$alerts"
check "fence-and-header-skipped" "fixed 0" "$(statuses) $rc"
rc=0
"$here/check-alert-fixes" --checkout "$co" --json <"$alerts" >"$TMP/out.json" 2>/dev/null || rc=$?
check "stdin" "fixed 0" "$(statuses) $rc"
rc=0
"$here/check-alert-fixes" --checkout "$co" - <"$alerts" >"$TMP/out.txt" 2>/dev/null || rc=$?
check "human-output" "0 1" "$rc $(grep -c '^FIXED ' "$TMP/out.txt")"

run "$TMP/does-not-exist"
check "missing-alert-file-is-usage-error" "64" "$rc"
rc=0
"$here/check-alert-fixes" "$alerts" >/dev/null 2>&1 || rc=$?
check "checkout-required" "64" "$rc"

# --- cargo ----------------------------------------------------------------------------------
cat >"$co/Cargo.lock" <<'TOML'
version = 4

[[package]]
name = "demo"
version = "0.1.0"

[[package]]
name = "zlib-ish"
version = "0.9.4"
source = "registry+https://example.test/index"

[[package]]
name = "zlib-ish"
version = "1.0.2"
source = "registry+https://example.test/index"

[[package]]
name = "demo-lib"
version = "0.5.0-beta.2"
source = "registry+https://example.test/index"
TOML
{
  alert 1 high zlib-ish Cargo.lock GHSA-mmmm-mmmm-mmmm 1.0.1
  alert 2 high zlib-ish Cargo.lock GHSA-mmmm-mmmm-mmmn 1.0.3
  alert 3 high zlib-ish Cargo.lock GHSA-mmmm-mmmm-mmmo 0.9.5
  alert 4 high demo-lib Cargo.lock GHSA-mmmm-mmmm-mmmp 0.5.0-beta.10
  alert 5 high demo Cargo.lock GHSA-mmmm-mmmm-mmmq 0.2.0
  alert 6 high absent Cargo.lock GHSA-mmmm-mmmm-mmmr 0.2.0
} >"$alerts"
run "$alerts"
# alert 1: 0.9.4 is on a lower line than 1.0.1 with no named fix -> cannot tell. 2: 1.0.2 < 1.0.3 -> vulnerable.
# 3: 0.9.4 < 0.9.5 same 0.9 line -> vulnerable. 4: beta.2 < beta.10 -> vulnerable. 5: local crate. 6: gone.
check "cargo-verdicts" "cannot_tell still_vulnerable still_vulnerable still_vulnerable cannot_tell gone" "$(statuses)"

# --- uv / PyPI --------------------------------------------------------------------------------
cat >"$co/uv.lock" <<'TOML'
version = 1

[[package]]
name = "Some_Lib"
version = "2.10.0"
source = { registry = "https://example.test/simple" }

[[package]]
name = "pre-lib"
version = "1.0rc1"
source = { registry = "https://example.test/simple" }

[[package]]
name = "demo"
version = "0.1.0"
source = { editable = "." }
TOML
{
  alert 1 high some-lib uv.lock GHSA-nnnn-nnnn-nnnn 2.9.0
  alert 2 high some.lib uv.lock GHSA-nnnn-nnnn-nnno 2.10.1
  alert 3 high pre-lib uv.lock GHSA-nnnn-nnnn-nnnp 1.0
  alert 4 high pre-lib uv.lock GHSA-nnnn-nnnn-nnnq 1.0rc1
} >"$alerts"
run "$alerts"
check "pypi-verdicts" "fixed still_vulnerable still_vulnerable fixed" "$(statuses)"

# --- base ref: unrelated movement --------------------------------------------------------------
repo="$TMP/repo"
mkdir -p "$repo"
git -C "$repo" init -q -b main
git -C "$repo" config user.email t@example.test
git -C "$repo" config user.name t
git -C "$repo" config commit.gpgsign false
cat >"$repo/package-lock.json" <<'JSON'
{ "lockfileVersion": 3, "packages": { "": {},
  "node_modules/named": { "version": "1.0.0" },
  "node_modules/bystander": { "version": "4.0.0" },
  "node_modules/steady": { "version": "1.0.0" },
  "node_modules/dropped": { "version": "1.0.0" } } }
JSON
git -C "$repo" add package-lock.json
git -C "$repo" commit -q -m base
cat >"$repo/package-lock.json" <<'JSON'
{ "lockfileVersion": 3, "packages": { "": {},
  "node_modules/named": { "version": "1.2.0" },
  "node_modules/bystander": { "version": "4.1.0" },
  "node_modules/steady": { "version": "1.0.0" },
  "node_modules/fresh": { "version": "0.3.0" } } }
JSON
alert 1 high named package-lock.json GHSA-oooo-oooo-oooo 1.1.0 >"$alerts"
rc=0
"$here/check-alert-fixes" --checkout "$repo" --base main --json "$alerts" >"$TMP/out.json" 2>/dev/null || rc=$?
check "movement-lists-unnamed-only" "bystander dropped fresh" "$(jq -r '[.unrelated_movement[].package] | join(" ")' "$TMP/out.json")"
check "movement-does-not-change-verdict" "fixed 0" "$(statuses) $rc"
check "dirty-lockfile-noted" "1" "$(jq -r '[.notes[] | select(test("uncommitted"))] | length' "$TMP/out.json")"
rc=0
"$here/check-alert-fixes" --checkout "$repo" --base main "$alerts" >"$TMP/out.txt" 2>/dev/null || rc=$?
check "movement-human" "1" "$(grep -c 'bystander (package-lock.json): 4.0.0 -> 4.1.0' "$TMP/out.txt")"
rc=0
"$here/check-alert-fixes" --checkout "$repo" --base no-such-ref "$alerts" >/dev/null 2>&1 || rc=$?
check "bad-base-ref" "64" "$rc"
rc=0
"$here/check-alert-fixes" --checkout "$repo" --base --json "$alerts" >/dev/null 2>&1 || rc=$?
check "base-ref-cannot-be-an-option" "64" "$rc"

if [ "$fails" -ne 0 ]; then
  echo "check-alert-fixes: $fails failed" >&2
  exit 1
fi
echo "check-alert-fixes: ok"
