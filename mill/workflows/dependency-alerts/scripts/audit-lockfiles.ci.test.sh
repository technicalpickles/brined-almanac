#!/usr/bin/env bash
# Single quotes on purpose: the backticks below are Markdown.
# shellcheck disable=SC2016
set -euo pipefail

# Runs audit-lockfiles with the real npm against a local registry, for the changes npm audit can't see:
# a lockfile that names a fixed version npm would not install. Nothing here needs the network.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
registry_pid=
trap '[[ -z $registry_pid ]] || kill "$registry_pid"; rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=$TMP/gitconfig GIT_CONFIG_NOSYSTEM=1
git config --global user.name t
git config --global user.email t@t.invalid
git config --global init.defaultBranch main
git config --global protocol.file.allow always

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

node "$here/audit-lockfiles.registry.cjs" "$TMP/port" "$TMP/down" "$TMP/log" &
registry_pid=$!
until [[ -s $TMP/port ]] || ! kill -0 "$registry_pid" 2>/dev/null; do sleep 0.1; done
[[ -s $TMP/port ]] || fail "the test registry did not start"
registry=http://127.0.0.1:$(cat "$TMP/port")/
touch "$TMP/user.npmrc" "$TMP/global.npmrc"

# npm waits up to a minute between retries of a download that fails, so the tests run npm without them.
mkdir "$TMP/bin"
printf '#!/bin/sh\nexec "%s" "$@" --fetch-retries=0\n' "$(command -v npm)" >"$TMP/bin/npm"
chmod +x "$TMP/bin/npm"
export PATH=$TMP/bin:$PATH

# lock DIR [FLAG...] writes the lockfile npm makes for DIR's package.json, as `npm install` would.
lock() {
  local dir=$1
  shift
  (cd "$dir" && npm install --package-lock-only --ignore-scripts --no-audit --no-fund --registry="$registry" \
    --cache="$TMP/cache" --userconfig="$TMP/user.npmrc" --globalconfig="$TMP/global.npmrc" "$@" >/dev/null)
}

# project NAME DEPENDENCIES [FLAG...] writes a package.json with DEPENDENCIES, a JSON object, and its lockfile.
project() {
  local name=$1 dependencies=$2
  shift 2
  mkdir "$TMP/$name"
  echo "{\"name\": \"fx\", \"version\": \"1.0.0\", $dependencies}" >"$TMP/$name/package.json"
  lock "$TMP/$name" "$@"
}

# manifest MINIMIST prints a package.json that needs mkdirp, which needs minimist ^1.2.5, and pins minimist.
manifest() { echo "{\"name\": \"fx\", \"version\": \"1.0.0\", \"dependencies\": {\"mkdirp\": \"0.5.5\", \"minimist\": \"$1\"}}"; }

# The vulnerable base and its fix, each as npm writes them.
for version in 1.2.5 1.2.6; do
  mkdir "$TMP/$version"
  manifest "$version" >"$TMP/$version/package.json"
  lock "$TMP/$version"
done

# edit FILE EXPRESSION changes the JSON in FILE, which the expression sees as `d`, `old` being the base's lockfile.
edit() {
  node -e '
    const fs = require("node:fs");
    const [file, expression, base] = process.argv.slice(1);
    const d = JSON.parse(fs.readFileSync(file, "utf8"));
    const old = JSON.parse(fs.readFileSync(base, "utf8"));
    eval(expression);
    fs.writeFileSync(file, JSON.stringify(d, null, 2));
  ' "$1" "$2" "$TMP/1.2.5/package-lock.json"
}

# checkout NAME [BASE HEAD] makes a clone whose origin/HEAD has the project BASE and an .npmrc for the test
# registry, plus BASE's npmrc file if it has one, and moves into it with HEAD's files in the tree, not yet
# committed. They default to minimist 1.2.5 and the fix from `npm install minimist@1.2.6`.
checkout() {
  local base=$TMP/${2:-1.2.5} head=$TMP/${3:-1.2.6}
  git init -q "$TMP/$1.origin"
  cd "$TMP/$1.origin"
  cp "$base/package.json" "$base/package-lock.json" .
  { echo "registry=$registry"; cat "$base/npmrc" 2>/dev/null || true; } >.npmrc
  git add -A && git commit -qm base
  git clone -q "$TMP/$1.origin" "$TMP/$1"
  cd "$TMP/$1"
  cp "$head/package.json" "$head/package-lock.json" .
}

commit() { git add -A && git commit -qm change; }

run() {
  local rc=0
  "$here/audit-lockfiles" >"$TMP/stdout" 2>"$TMP/stderr" || rc=$?
  [[ $rc -eq $1 ]] || fail "$(basename "$PWD"): exit $rc, wanted $1: $(cat "$TMP/stderr")"
  [[ -z $(git status --porcelain) ]] || fail "$(basename "$PWD"): left the tree dirty"
  report=$(cat .git/dependency-audit.md)
}

has() { [[ $report == *"$1"* ]] || fail "$(basename "$PWD"): no '$1' in: $report"; }
hasnt() { [[ $report != *"$1"* ]] || fail "$(basename "$PWD"): '$1' in: $report"; }

# The fix npm itself made passes.
checkout clean-fix
commit
run 0
has '`package-lock.json`: 1 vulnerable package(s) before, 0 after, and npm ci installs it as written'
has 'Cleared by this change'
hasnt 'NOT'

# The four changes npm audit reads as fixed. Each fails, and none is called cleared.
checkout old-download
edit package-lock.json 'Object.assign(d.packages["node_modules/minimist"], {
  resolved: old.packages["node_modules/minimist"].resolved, integrity: old.packages["node_modules/minimist"].integrity })'
commit
run 1
has 'the lockfile says `minimist@1.2.6`, npm installs `minimist@1.2.5`'
hasnt 'Cleared by'
grep -q 'not by editing the lockfile' "$TMP/stderr" || fail "old-download: the next prompt is not in stderr"

checkout old-hash
edit package-lock.json 'd.packages["node_modules/minimist"].integrity = old.packages["node_modules/minimist"].integrity'
commit
run 1
has 'npm ci refuses it, `EINTEGRITY`'
[[ $report == "NOT FIXED: npm ci does not install what a lockfile says."$'\n'* ]] || fail "old-hash: $report"
hasnt 'Cleared by'

checkout manifest-pins-old
cp "$TMP/1.2.5/package.json" .
commit
run 1
has 'npm ci refuses it, `EUSAGE`'
hasnt 'Cleared by'

checkout entry-deleted
edit package-lock.json 'delete d.packages["node_modules/minimist"]'
commit
run 1
has 'npm ci refuses it, `EUSAGE`'
hasnt 'Cleared by'

# A workspace: npm ci needs each member's manifest beside the lockfile.
checkout workspace
mkdir -p packages/app
manifest 1.2.6 >packages/app/package.json
echo '{"name": "root", "version": "1.0.0", "workspaces": ["packages/*"]}' >package.json
lock .
commit
run 0
has '0 after, and npm ci installs it as written'
has 'Cleared by this change'

# A download from anywhere but the registry is not installed or trusted.
checkout other-host
edit package-lock.json 'd.packages["node_modules/minimist"].resolved = "http://127.0.0.2:9/minimist-1.2.6.tgz"'
commit
run 3
has 'comes from `http?//127.0.0.2?9/minimist-1.2.6.tgz`, not a registry'
hasnt 'Cleared by'

# The user's own npm settings don't reach npm ci. With this one it would install nothing.
checkout user-settings
commit
export npm_config_dry_run=true
run 0
has 'npm ci installs it as written'
unset npm_config_dry_run

# A copy npm installs from inside another package's tarball counts, though the lockfile leaves it out.
project bundled '"dependencies": {"bundled": "1.0.0"}'
checkout bundled-omitted bundled bundled
edit package-lock.json 'delete d.packages["node_modules/bundled/node_modules/minimist"]'
commit
run 1
has '`node_modules/bundled/node_modules/minimist` is installed, and the lockfile doesn'"'"'t list it'
hasnt 'Cleared by'

# A package for another platform is installed and compared too. A base with minimist 1.2.5 that only an
# aix-only package needs, and a change that renames it 1.2.6 and keeps the old download.
project platform '"dependencies": {"has-optional": "1.0.0"}'
edit "$TMP/platform/package-lock.json" 'Object.assign(d.packages["node_modules/minimist"], old.packages["node_modules/minimist"])'
checkout other-platform platform platform
edit package-lock.json 'd.packages["node_modules/minimist"].version = "1.2.6"'
commit
run 1
has 'the lockfile says `minimist@1.2.6`, npm installs `minimist@1.2.5`'
hasnt 'Cleared by'

# npm drops an optional package whose download doesn't match its hash, and exits 0.
project optional '"optionalDependencies": {"minimist": "^1.2.5"}'
cp -R "$TMP/optional" "$TMP/optional-fix"
edit "$TMP/optional/package-lock.json" 'Object.assign(d.packages["node_modules/minimist"], old.packages["node_modules/minimist"])'
checkout optional-old-hash optional optional-fix
edit package-lock.json 'd.packages["node_modules/minimist"].integrity = old.packages["node_modules/minimist"].integrity'
commit
run 1
has '`node_modules/minimist` is not installed'
hasnt 'Cleared by'

# A git dependency with no download in the lockfile is refused before npm runs. Cloned, its .npmrc would name
# the program npm uses as git while it prepares the clone.
repository() { git -C "$1" init -q && git -C "$1" add -A && git -C "$1" commit -qm "$1"; }
mkdir "$TMP/inner" "$TMP/gitdep"
echo '{"name": "inner", "version": "1.0.0"}' >"$TMP/inner/package.json"
repository "$TMP/inner"
echo "{\"name\": \"gitdep\", \"version\": \"1.0.0\", \"scripts\": {\"prepare\": \"true\"},
  \"devDependencies\": {\"inner\": \"git+file://$TMP/inner\"}}" >"$TMP/gitdep/package.json"
echo 'git=./program' >"$TMP/gitdep/.npmrc"
printf '#!/bin/sh\ntouch "%s"\nexec git "$@"\n' "$TMP/program-ran" >"$TMP/gitdep/program"
chmod +x "$TMP/gitdep/program"
repository "$TMP/gitdep"
checkout git-dependency
edit package.json 'd.dependencies.gitdep = "git+file://'"$TMP"'/gitdep"'
edit package-lock.json 'd.packages[""].dependencies.gitdep = "git+file://'"$TMP"'/gitdep"; d.packages["node_modules/gitdep"] = {version: "1.0.0"}'
commit
run 3
has 'npm ci was not run, because `package.json` asks for `gitdep`'
[[ ! -e $TMP/program-ran ]] || fail "git-dependency: npm ran the program in the dependency's .npmrc"

# The base's legacy-peer-deps reaches npm ci, so a lockfile npm wrote with it is installed as written.
project legacy '"dependencies": {"minimist": "1.2.5", "peer": "1.0.0"}' --legacy-peer-deps
echo 'legacy-peer-deps=true' >"$TMP/legacy/npmrc"
project legacy-fix '"dependencies": {"peer": "1.0.0"}' --legacy-peer-deps
checkout legacy-peer-deps legacy legacy-fix
commit
run 0
has 'npm ci installs it as written'
has 'Cleared by this change'

# A registry that can't be reached is no answer, never a fix.
checkout unreachable
commit
touch "$TMP/down"
run 3
rm "$TMP/down"
[[ $report == 'NOT CHECKED'* ]] || fail "unreachable: $report"
has 'npm ci did not finish, `ECONNRESET`'
hasnt 'Cleared by'

# A package for another platform can carry copies npm left out of the lockfile, because it never unpacked the
# package. A fixed one is no failure, and the hoisted copy it makes needless isn't either.
project foreign '"optionalDependencies": {"aix-bundle": "1.0.0"}, "dependencies": {"growl": "1.9.2"}'
edit "$TMP/foreign/package-lock.json" 'delete d.packages["node_modules/aix-bundle/node_modules/minimist"];
  d.packages["node_modules/minimist"] = { ...old.packages["node_modules/minimist"], optional: true }'
cp -R "$TMP/foreign" "$TMP/foreign-fix"
edit "$TMP/foreign-fix/package-lock.json" 'delete d.packages["node_modules/minimist"]'
checkout foreign-bundle foreign foreign
echo change >note
commit
run 0
has 'npm ci installs it as written'
checkout foreign-bundle-fix foreign foreign-fix
commit
run 0
has 'Cleared by this change'

# A vulnerable one is reported, and nothing it is in is called cleared.
project foreign-old '"optionalDependencies": {"aix-bundle": "2.0.0"}, "dependencies": {"minimist": "1.2.5"}'
project foreign-old-fix '"optionalDependencies": {"aix-bundle": "2.0.0"}, "dependencies": {"minimist": "1.2.6"}'
for name in foreign-old foreign-old-fix; do
  edit "$TMP/$name/package-lock.json" 'delete d.packages["node_modules/aix-bundle/node_modules/minimist"]'
done
checkout foreign-vulnerable foreign-old foreign-old-fix
commit
run 0
has '`node_modules/aix-bundle/node_modules/minimist` `1.2.5`'
hasnt 'Cleared by'
checkout foreign-added 1.2.6 foreign-old-fix
commit
run 1
has 'Added by this change'

# npm 10 takes what is inside a package with its own shrinkwrap from there, and skips what's for another platform.
project wrapped '"dependencies": {"wrapped": "1.0.0", "minimist": "1.2.5"}'
project wrapped-fix '"dependencies": {"wrapped": "1.0.0", "minimist": "1.2.6"}'
for name in wrapped wrapped-fix; do
  edit "$TMP/$name/package-lock.json" 'd.packages["node_modules/wrapped"].hasShrinkwrap = true;
    const leaf = d.packages["node_modules/aix-leaf"] ?? d.packages["node_modules/wrapped/node_modules/aix-leaf"];
    delete d.packages["node_modules/aix-leaf"]; d.packages["node_modules/wrapped/node_modules/aix-leaf"] = leaf;'
done
checkout shrinkwrap wrapped wrapped-fix
commit
run 0
has 'Cleared by this change'
checkout shrinkwrap-lie wrapped wrapped-fix
edit package-lock.json 'd.packages["node_modules/wrapped/node_modules/aix-leaf"].version = "1.0.1"'
commit
run 1
has 'the lockfile says `aix-leaf@1.0.1`, npm installs `aix-leaf@1.0.0`'

# npm 11 doesn't audit a package in the repository itself, so moving the old code there clears nothing.
# local_minimist PACKAGE.JSON HEAD-LOCK-EDIT commits minimist 1.2.5 under vendor/ as a workspace.
local_minimist() {
  mkdir -p vendor/minimist
  echo '{"name": "minimist", "version": "1.2.5"}' >vendor/minimist/package.json
  echo "$1" >package.json
  rm package-lock.json
  lock .
  edit package-lock.json "$2"
  commit
}
root='{"name": "fx", "version": "1.0.0", "workspaces": ["vendor/minimist"], "dependencies": {"mkdirp": "0.5.5"}}'
checkout workspace-copy
local_minimist "$root" ''
run 3
has '`minimist` is a package in this repository'
hasnt 'Cleared by'
checkout workspace-lie
local_minimist "$root" 'd.packages["vendor/minimist"].version = "1.2.6"'
run 3
hasnt 'Cleared by'

# refused NAME WHY [FILE EDIT]... changes the clean fix, and wants npm ci not to run.
refused() {
  local why=$2
  checkout "$1"
  shift 2
  while (($#)); do
    edit "$1" "$2"
    shift 2
  done
  commit
  run 3
  has "$why"
  hasnt 'Cleared by'
}
refused dot-directory 'asks for `minimist` as `.vendor`' package.json 'd.dependencies.minimist = ".vendor"'
refused local-tarball 'asks for `minimist` as `old.tgz`' package.json 'd.dependencies.minimist = "old.tgz"'
refused entry-git 'asks for `x` as' package-lock.json 'd.packages["node_modules/mkdirp"].dependencies.x = "git+file:///x"'
refused entry-outside 'is outside it' package-lock.json 'd.packages["../x"] = {version: "1.0.0"}'
refused link-outside 'is outside it' package-lock.json 'd.packages["node_modules/x"] = {link: true, resolved: "../x"}'
refused entry-version 'has version' package-lock.json 'd.packages["node_modules/minimist"].version = "file:../x"'
refused entry-name 'is named' package-lock.json \
  'd.packages["node_modules/minimist"] = {name: "http://localhost/x.tgz?", version: "1.2.6"}'
refused entry-key 'is named' package-lock.json 'd.packages["node_modules/http:x?"] = {version: "1.2.6"}'
checkout workspace-git
mkdir -p packages/app
manifest 1.2.6 >packages/app/package.json
echo '{"name": "root", "version": "1.0.0", "workspaces": ["packages/*"]}' >package.json
lock .
edit packages/app/package.json 'd.dependencies.x = "git+file:///x"'
commit
run 3
has '`packages/app/package.json` asks for `x`'

# A real install reads the change's .npmrc, and the check reads the base's.
checkout npmrc-changed
echo "registry=http://localhost:${registry##*:}" >.npmrc
commit
run 3
has 'this change alters the `.npmrc` beside it'
hasnt 'Cleared by'

# A package.json above the lockfile can't claim the scratch copy as its workspace, so its .npmrc sends no
# variable anywhere. And the run's own tokens go nowhere, even if the base's .npmrc names one.
export GITHUB_TOKEN=canary-token
mkdir "$TMP/token-base"
cp "$TMP/1.2.5/package.json" "$TMP/1.2.5/package-lock.json" "$TMP/token-base/"
echo "//${registry#http://}:_authToken=\${GITHUB_TOKEN}" >"$TMP/token-base/npmrc"
checkout token token-base token-base
git checkout -q -B main
git checkout -q origin/HEAD -- .
mkdir sub
git mv package.json package-lock.json .npmrc sub/
commit
git update-ref refs/remotes/origin/main HEAD
cp "$TMP/1.2.6/package.json" "$TMP/1.2.6/package-lock.json" sub/
claim=.git/dependency-audit.tmp/$(git rev-parse HEAD)
manifest 1.2.6 >package.json
cp sub/package-lock.json .
edit package.json "d.name = 'root'; d.workspaces = ['$claim']"
edit package-lock.json "d.name = d.packages[''].name = 'root'; d.packages[''].workspaces = ['$claim'];
  d.packages['node_modules/fx'] = {resolved: '$claim', link: true};
  d.packages['$claim'] = {name: 'fx', version: '1.0.0', dependencies: {mkdirp: '0.5.5', minimist: '1.2.5'}}"
{ echo "registry=http://localhost:${registry##*:}"; echo "//localhost:${registry##*:}:_authToken=\${GITHUB_TOKEN}"; } >.npmrc
commit
: >"$TMP/log"
run 3
has '`sub/package-lock.json`: 1 vulnerable package(s) before, 0 after'
! grep -q 'canary-token' "$TMP/log" || fail "token: npm sent it: $(grep canary-token "$TMP/log")"
! grep -q '^localhost' "$TMP/log" || fail "token: npm asked the change's registry"
unset GITHUB_TOKEN

# npm ci runs no scripts.
checkout scripts
edit package.json "d.scripts = {preinstall: 'touch $TMP/script-ran'}"
commit
run 0
[[ ! -e $TMP/script-ran ]] || fail "scripts: npm ci ran one"

# git replace can't show the check another file than the commit holds.
checkout git-replace
good=$(git hash-object -w package-lock.json)
cp "$TMP/1.2.5/package-lock.json" .
echo >>package-lock.json
commit
git replace "$(git rev-parse HEAD:package-lock.json)" "$good"
"$here/audit-lockfiles" 2>/dev/null || true
report=$(cat .git/dependency-audit.md)
hasnt 'Cleared by'

# npm ci drops an entry marked extraneous.
checkout extraneous
edit package-lock.json 'd.packages["node_modules/peer"] = {version: "1.0.0", extraneous: true}'
commit
run 0
has 'Cleared by this change'

# A lockfile npm ci already refused, which the change didn't touch, is not checked and not the change's fault.
checkout stale-elsewhere
git checkout -q -B main
mkdir -p sub
cp "$TMP/1.2.6/package.json" .npmrc sub/
cp "$TMP/1.2.5/package-lock.json" sub/
cp "$TMP/1.2.5/package.json" "$TMP/1.2.5/package-lock.json" .
commit
git update-ref refs/remotes/origin/main HEAD
cp "$TMP/1.2.6/package.json" "$TMP/1.2.6/package-lock.json" .
commit
run 3
has '`sub/package-lock.json`: npm ci refuses it, `EUSAGE`, and this change didn'"'"'t touch it'
has 'Cleared by this change'

# Versions npm reads as the same are the same.
project spelled '"dependencies": {"tagged": "1.0.0", "built": "1.0.0", "bom": "1.0.0", "minimist": "1.2.5"}'
project spelled-fix '"dependencies": {"tagged": "1.0.0", "built": "1.0.0", "bom": "1.0.0", "minimist": "1.2.6"}'
checkout version-spelling spelled spelled-fix
commit
run 0
has 'Cleared by this change'

echo "audit-lockfiles ci: ok"
