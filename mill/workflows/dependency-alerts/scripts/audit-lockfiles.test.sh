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
touch "$TMP/forgotten"
{
  printf '#!/usr/bin/env node\nconst TMP = "%s";\n' "$TMP"
  cat <<'STUB'
const fs = require("node:fs");
if (process.argv[2] === "--version") return console.log("0.0.0-stub");
// ci installs exactly what the lockfile names. audit-lockfiles.ci.test.sh runs the real one.
if (process.argv[2] === "ci") {
  const lock = JSON.parse(fs.readFileSync(fs.existsSync("npm-shrinkwrap.json") ? "npm-shrinkwrap.json" : "package-lock.json"));
  for (const [at, { name, version }] of Object.entries(lock.packages).filter(([at]) => at.includes("node_modules/"))) {
    fs.mkdirSync(at, { recursive: true });
    fs.writeFileSync(`${at}/package.json`, JSON.stringify({ name: name ?? at.split("node_modules/").pop(), version }));
  }
  return;
}
const report = (vulnerabilities) => console.log(JSON.stringify({ auditReportVersion: 2, vulnerabilities }));
// npm reports a clean audit when it is offline, and when the registry answers {}. A flag beats .npmrc.
const rc = fs.existsSync(".npmrc") ? fs.readFileSync(".npmrc", "utf8") : "";
const offline = /^offline=true/m.test(rc) || process.env.npm_config_offline === "true";
if ((offline && !process.argv.includes("--offline=false")) || /^registry=.*empty/m.test(rc)) return report({});
if (fs.existsSync(`${TMP}/down`)) {
  console.log(JSON.stringify({ message: "request failed", error: { summary: "", detail: "" } }));
  process.exit(1);
}
const file = ["npm-shrinkwrap.json", "package-lock.json"].find((name) => fs.existsSync(name));
const lock = JSON.parse(fs.readFileSync(file, "utf8"));
const bad = (id, wanted) => {
  const nodes = Object.keys(lock.packages).filter((at) => at.endsWith("/minimist") && wanted(lock.packages[at].version));
  return nodes.length ? [{ nodes, via: { source: 1, url: `https://github.com/advisories/${id}` } }] : [];
};
const hits = [...bad("GHSA-xvch-5gv4-984h", (v) => v.startsWith("0.")), ...bad("GHSA-made-up00-0000", (v) => v === "9.9.9")];
const vulnerabilities = {};
const forgotten = fs.readFileSync(`${TMP}/forgotten`, "utf8").trim().split(" ");
for (const name of ["growl", "marsdb", "node-serialize"].filter((known) => !forgotten.includes(known))) {
  const nodes = Object.keys(lock.packages).filter((at) => at.endsWith(`node_modules/${name}`));
  if (nodes.length) vulnerabilities[name] = { name, nodes, via: [{ source: 2, url: "https://github.com/advisories/GHSA-cana-ryyy-0000" }] };
}
if (hits.length) {
  vulnerabilities.minimist = { name: "minimist", via: hits.map((h) => h.via), nodes: hits.flatMap((h) => h.nodes) };
  vulnerabilities.mkdirp = { name: "mkdirp", via: ["minimist"], nodes: ["node_modules/mkdirp"] };
}
report(vulnerabilities);
process.exit(hits.length ? 1 : 0);
STUB
} >"$TMP/bin/npm"
chmod +x "$TMP/bin/npm"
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
has 'Only npm lockfiles were read'
has "Compared base \`$(git rev-parse origin/HEAD)\` with \`$(git rev-parse HEAD)\`"
has '`package-lock.json`: 1 vulnerable package(s) before, 1 after'
hasnt 'growl'
has '`node_modules/mkdirp/node_modules/minimist` `0.0.8`'
has 'GHSA-xvch-5gv4-984h'
hasnt 'Cleared by this change'
hasnt 'NOT'

# An .npmrc can make npm report a clean audit it never did. One the change alters is not checked.
for setting in offline=true registry=http://127.0.0.1:1/empty; do
  checkout "change-${setting%%=*}"
  echo "$setting" >.npmrc
  commit
  run 3
  has 'this change alters the `.npmrc` beside it'
  hasnt 'Cleared by this change'
done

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

# One lockfile that npm can't answer for is named, and is never called cleared.
checkout half
git checkout -q -B main
mkdir web
cp package.json package-lock.json web/
echo 'registry=http://127.0.0.1:1/empty' >web/.npmrc
commit
git update-ref refs/remotes/origin/main HEAD
lock - 1.2.8 >package-lock.json
lock - 1.2.8 >web/package-lock.json
commit
run 3
[[ $report == 'NOT FULLY CHECKED'* ]] || fail "half: $report"
has '`web/package-lock.json`: npm did not report a package that is known to be vulnerable'
hasnt '`minimist` in `web/package-lock.json`'

# The planted packages depend on live advisories. Losing some is fine, and losing all is not a pass.
checkout stale-canary
lock - 1.2.8 >package-lock.json
commit
echo 'growl marsdb' >"$TMP/forgotten"
run 0
echo 'growl marsdb node-serialize' >"$TMP/forgotten"
run 3
[[ $report == 'NOT CHECKED'* ]] || fail "stale-canary: $report"
hasnt 'Cleared by'
: >"$TMP/forgotten"

# A package the repository really uses is never planted over.
checkout uses-canary
sed 's/"node_modules\/mkdirp": /"node_modules\/growl": {"version": "1.9.2"}, &/' package-lock.json >"$TMP/l"
cp "$TMP/l" package-lock.json
commit
git update-ref refs/remotes/origin/main HEAD
git commit -q --allow-empty -m change
run 0
has '`growl` in `package-lock.json`'

# A repository that already has all of them leaves the check with nothing to plant, and the report says so.
checkout has-every-canary
others='"node_modules/growl": {"version": "1.9.2"}, "node_modules/marsdb": {"version": "0.6.11"}, "node_modules/node-serialize": {"version": "0.0.4"},'
sed "s|\"node_modules/mkdirp\": |$others &|" package-lock.json >"$TMP/l"
cp "$TMP/l" package-lock.json
commit
git update-ref refs/remotes/origin/main HEAD
git commit -q --allow-empty -m change
run 3
[[ $report == 'NOT CHECKED'* ]] || fail "has-every-canary: $report"
has '`package-lock.json`: it already has every package this check adds'
hasnt 'npm did not report'

# The session can write the checkout's git config. No setting may run a program, and in a partial clone git
# would fetch an object that is missing.
checkout git-config
mkdir web
git mv package.json package-lock.json web/
lock - 1.2.8 >web/package-lock.json
echo '*.json diff=x filter=x' >.gitattributes
commit
printf '#!/bin/sh\ntouch "%s"\n' "$TMP/ran" >"$TMP/program"
chmod +x "$TMP/program"
git config log.showSignature true
git config remote.origin.promisor true
for setting in gpg.program core.fsmonitor core.pager diff.external diff.x.command diff.x.textconv remote.origin.uploadpack; do
  git config "$setting" "$TMP/program"
done
"$here/audit-lockfiles" 2>"$TMP/stderr" || fail "git-config: $(cat "$TMP/stderr")"
gone=$(git rev-parse origin/HEAD:package-lock.json)
rm -f ".git/objects/${gone:0:2}/${gone:2}"
"$here/audit-lockfiles" 2>"$TMP/stderr" && fail "git-config: it read a missing lockfile"
[[ ! -e $TMP/ran ]] || fail "a program in the git config ran"

# npm itself honours offline in the user's own settings unless it is told not to.
checkout user-offline
export npm_config_offline=true
git commit -q --allow-empty -m change
run 0
has '1 vulnerable package(s) left'
unset npm_config_offline

# All of npm's runs share one time limit, so the report is written before mill stops the step. The clock here
# says 13 minutes have passed as soon as the check has started.
checkout slow
lock - 1.2.8 >package-lock.json
commit
echo 'const now = Date.now; let asked = 0; Date.now = () => now() + (asked++ ? 13 * 60 * 1000 : 0);' >"$TMP/clock.cjs"
export NODE_OPTIONS="--require=$TMP/clock.cjs"
run 3
unset NODE_OPTIONS
[[ $report == 'NOT CHECKED'* ]] || fail "slow: $report"
has '`ETIMEDOUT`'

# A new copy of a package that was already vulnerable brings no new advisory, and still fails.
checkout new-copy
lock 0.0.10 0.0.8 >package-lock.json
commit
run 1
has '`minimist` in `package-lock.json`: a new copy, `node_modules/minimist` `0.0.10`'

# The old copy can move to make room for the new one, and the new one is still what gets named.
checkout new-copy-swap
git checkout -q -B main
sed 's/node_modules\/mkdirp\/node_modules\/minimist/node_modules\/minimist/' package-lock.json >"$TMP/l"
cp "$TMP/l" package-lock.json
commit
git update-ref refs/remotes/origin/main HEAD
lock 0.0.10 0.0.8 >package-lock.json
commit
run 1
has 'a new copy, `node_modules/minimist` `0.0.10`'
hasnt 'a new copy, `node_modules/mkdirp'

# A copy that moved up and is still vulnerable is progress, not a new copy.
checkout partway
lock - 0.1.0 >package-lock.json
commit
run 0
hasnt 'Added by'

# The same copy hoisted is not a new one.
checkout hoisted
sed 's/node_modules\/mkdirp\/node_modules\/minimist/node_modules\/minimist/' package-lock.json >"$TMP/l"
cp "$TMP/l" package-lock.json
commit
run 0
hasnt 'Added by'

# A moved lockfile is compared with where it was.
checkout moved
mkdir web
git mv package.json package-lock.json web/
commit
run 0
hasnt 'Added by'
has '`web/package-lock.json` (was `package-lock.json`): 1 vulnerable package(s) before, 1 after'
checkout renamed
git mv package-lock.json npm-shrinkwrap.json
commit
run 0
hasnt 'Added by'

# The session can move origin/HEAD. A change compared with itself shows nothing.
checkout no-change
lock - 9.9.9 >package-lock.json
commit
git update-ref refs/remotes/origin/main HEAD
run 3
[[ $report == 'NOT CHECKED: the base commit '* ]] || fail "no-change: $report"
has "$(git rev-parse HEAD)"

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
