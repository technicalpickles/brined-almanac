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

node "$here/audit-lockfiles.registry.cjs" "$TMP/port" "$TMP/down" &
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

echo "audit-lockfiles ci: ok"
