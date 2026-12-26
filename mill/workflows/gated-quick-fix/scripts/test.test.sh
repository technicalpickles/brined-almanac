#!/usr/bin/env bash
set -euo pipefail

# Runs the test step's script with the real npm on fixture projects that have no dependencies, so
# nothing here needs the network.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() {
  echo "FAIL: $*" >&2
  sed 's/^/  stderr: /' "$TMP/err" >&2
  exit 1
}

# project SCRIPTS makes a project whose package.json has SCRIPTS, a JSON object, and its lockfile.
project() {
  rm -rf "$TMP/repo"
  mkdir "$TMP/repo"
  echo "{\"name\": \"fx\", \"version\": \"1.0.0\", \"scripts\": $1}" >"$TMP/repo/package.json"
  echo '{"name": "fx", "version": "1.0.0", "lockfileVersion": 3, "requires": true, "packages": {"": {"name": "fx", "version": "1.0.0"}}}' \
    >"$TMP/repo/package-lock.json"
}

# run WANT: the script ends with status WANT and leaves stdout empty, because mill drops stdout.
run() {
  local rc=0
  (cd "$TMP/repo" && "$here/test") >"$TMP/out" 2>"$TMP/err" || rc=$?
  [[ $rc == "$1" ]] || fail "exit $rc, want $1"
  [[ ! -s $TMP/out ]] || fail "it wrote to stdout: $(cat "$TMP/out")"
}
says() { grep -qF -- "$1" "$TMP/err" || fail "stderr doesn't say [$1]"; }

project '{"build": "echo made > built", "test": "cat built"}'
run 0
says made

project '{"test": "echo the-assertion-that-failed; exit 1"}'
run 1
says the-assertion-that-failed

project '{"build": "echo type-error; exit 2", "test": "touch tested"}'
run 2
says type-error
[[ ! -e $TMP/repo/tested ]] || fail "the tests ran after a failed build"

project '{"test": "touch tested"}'
rm "$TMP/repo/package-lock.json"
run 1
[[ ! -e $TMP/repo/tested ]] || fail "the tests ran without an install"

project '{}'
run 1
says 'Missing script: "test"'

rm "$TMP/repo/package.json"
run 1
says "this step only knows npm"

echo "gated-quick-fix test step: ok"
