#!/usr/bin/env bash
# Single quotes on purpose: the backticks below are Markdown.
# shellcheck disable=SC2016
set -euo pipefail

# Runs audit-lockfiles on fixture checkouts. npm is a stub that answers from the minimist versions in
# the lockfile it is given, so nothing here needs the network. AUDIT_REAL_NPM=1 uses the real npm.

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

# minimist below 1.2.6 has GHSA-xvch-5gv4-984h. 9.9.9 is made up, and has a made-up advisory.
mkdir "$TMP/bin"
cat >"$TMP/bin/npm" <<'STUB'
#!/usr/bin/env node
const fs = require("node:fs");
if (process.argv[2] === "--version") return console.log("0.0.0-stub");
if (fs.existsSync(process.env.STUB_REGISTRY_DOWN ?? "")) {
  console.log(JSON.stringify({ message: "request failed", error: { summary: "", detail: "" } }));
  process.exit(1);
}
const lock = JSON.parse(fs.readFileSync("package-lock.json", "utf8"));
const bad = (id, wanted) => {
  const nodes = Object.keys(lock.packages).filter((at) => at.endsWith("/minimist") && wanted(lock.packages[at].version));
  return nodes.length ? [{ nodes, via: { source: 1, url: `https://github.com/advisories/${id}` } }] : [];
};
const hits = [...bad("GHSA-xvch-5gv4-984h", (v) => v.startsWith("0.")), ...bad("GHSA-made-up00-0000", (v) => v === "9.9.9")];
const vulnerabilities = {};
if (hits.length) {
  vulnerabilities.minimist = { name: "minimist", via: hits.map((h) => h.via), nodes: hits.flatMap((h) => h.nodes) };
  vulnerabilities.mkdirp = { name: "mkdirp", via: ["minimist"], nodes: ["node_modules/mkdirp"] };
}
console.log(JSON.stringify({ auditReportVersion: 2, vulnerabilities }));
process.exit(hits.length ? 1 : 0);
STUB
chmod +x "$TMP/bin/npm"
export STUB_REGISTRY_DOWN=$TMP/down
[[ -n ${AUDIT_REAL_NPM:-} ]] || export PATH=$TMP/bin:$PATH

# lock TOP NESTED prints a lockfile where mkdirp 0.5.1 has its own minimist NESTED. TOP is a direct
# dependency on minimist, or - for none.
lock() {
  local top=''
  [[ $1 == - ]] || top="\"node_modules/minimist\": {\"version\": \"$1\"},"
  cat <<JSON
{"name": "fx", "version": "1.0.0", "lockfileVersion": 3, "requires": true, "packages": {
  "": {"name": "fx", "version": "1.0.0", "dependencies": {"mkdirp": "0.5.1"}},
  $top
  "node_modules/mkdirp": {"version": "0.5.1", "dependencies": {"minimist": "0.0.8"}},
  "node_modules/mkdirp/node_modules/minimist": {"version": "$2"}}}
JSON
}

# checkout NAME makes a clone whose origin/HEAD has the vulnerable lockfile, and moves into it.
checkout() {
  git init -q "$TMP/$1.origin"
  cd "$TMP/$1.origin"
  echo '{"name": "fx", "version": "1.0.0", "dependencies": {"mkdirp": "0.5.1"}}' >package.json
  lock - 0.0.8 >package-lock.json
  git add -A && git commit -qm base
  git clone -q "$TMP/$1.origin" "$TMP/$1"
  cd "$TMP/$1"
}

commit() { git add -A && git commit -qm change; }

# run WANT_EXIT audits the checkout and leaves the report in $report.
run() {
  local rc=0
  "$here/audit-lockfiles" >"$TMP/stdout" 2>"$TMP/stderr" || rc=$?
  [[ $rc -eq $1 ]] || fail "$(basename "$PWD"): exit $rc, wanted $1: $(cat "$TMP/stderr")"
  [[ ! -s $TMP/stdout ]] || fail "$(basename "$PWD"): wrote to stdout"
  [[ -z $(git status --porcelain) ]] || fail "$(basename "$PWD"): left the tree dirty"
  report=$(cat .git/dependency-audit.md)
}

has() { [[ $report == *"$1"* ]] || fail "$(basename "$PWD"): no '$1' in: $report"; }
hasnt() { [[ $report != *"$1"* ]] || fail "$(basename "$PWD"): '$1' in: $report"; }

# `npm install minimist@1.2.8` adds a direct dependency and leaves mkdirp's own copy alone. The report
# has to name that copy. It is not a failure: some copies can't move.
checkout nested
lock 1.2.8 0.0.8 >package-lock.json
commit
run 0
has '1 vulnerable package(s) left in 1 npm lockfile(s)'
has '`node_modules/mkdirp/node_modules/minimist` `0.0.8`'
has 'GHSA-xvch-5gv4-984h'
hasnt 'Cleared by this change'
hasnt 'NOT'

# The same copy moved, as an override would move it.
checkout fixed
lock - 1.2.8 >package-lock.json
commit
run 0
has '0 vulnerable package(s) left'
has 'Cleared by this change'
hasnt 'NOT'

if [[ -n ${AUDIT_REAL_NPM:-} ]]; then
  echo "audit-lockfiles: ok against the real npm"
  exit 0
fi

# A change that brings in an advisory fails, and the next prompt says which.
checkout added
lock - 9.9.9 >package-lock.json
commit
run 1
grep -q 'GHSA-made-up00-0000' "$TMP/stderr" || fail "added: the advisory is not in stderr"

# An unreachable registry exits 1 like a finding does. It has to read as no answer.
checkout unreachable
lock - 1.2.8 >package-lock.json
commit
touch "$TMP/down"
run 3
rm "$TMP/down"
[[ $report == 'NOT CHECKED'* ]] || fail "unreachable: $report"

# No npm at all.
checkout no-npm
lock - 1.2.8 >package-lock.json
commit
mkdir "$TMP/broken"
printf '#!/bin/sh\nexit 127\n' >"$TMP/broken/npm"
chmod +x "$TMP/broken/npm"
saved=$PATH
PATH=$TMP/broken:$PATH
run 3
PATH=$saved
[[ $report == 'NOT CHECKED'* ]] || fail "no-npm: $report"

# No base to compare with.
checkout no-base
git remote remove origin
run 3
[[ $report == 'NOT CHECKED'* ]] || fail "no-base: $report"

# A lockfile npm can't read is named, even when the npm one is clean.
checkout mixed
lock - 1.2.8 >package-lock.json
mkdir api
touch api/Cargo.lock
commit
run 3
[[ $report == 'NOT FULLY CHECKED'* ]] || fail "mixed: $report"
has '`api/Cargo.lock`: this check reads npm lockfiles only'

# Deleting the lockfile clears nothing.
checkout deleted
git rm -q package-lock.json && git commit -qm change
run 3
[[ $report == 'NOT CHECKED'* ]] || fail "deleted: $report"
has 'this change deletes it'
hasnt 'Cleared by'

# Nothing found before or after means npm doesn't know the alerts, not that they are fixed.
checkout unknown
lock - 1.2.8 >package-lock.json
commit
git update-ref refs/remotes/origin/main HEAD
git commit -q --allow-empty -m change
run 3
has 'found nothing before the change either'

# A stale report never survives to be read as this run's.
checkout stale
echo 'all clear' >.git/dependency-audit.md
git remote remove origin
run 3
hasnt 'all clear'

echo "audit-lockfiles: ok"
