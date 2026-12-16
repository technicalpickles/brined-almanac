#!/usr/bin/env bash
set -euo pipefail

# scripts/install-mill-start with its own $HOME and stubs for launchctl and plutil, so no agent is
# ever loaded. Python reads the plist, so this runs on Linux too.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Found before HOME changes, because a version manager's python3 looks there for its settings.
python=$(python3 -c 'import sys; print(sys.executable)')
export HOME=$TMP/home
export MILL_START_CHECKOUT=$repo
export BRINED_ALMANAC_STATE=$TMP/state
mkdir -p "$HOME" "$TMP/bin"
cat >"$TMP/bin/launchctl" <<STUB
#!/usr/bin/env bash
[ "\$1" = print ] || echo "\$*" >>"$TMP/launchctl"
case "\$1" in
  print) [ -e "$TMP/loaded" ] ;;
  bootout) rm "$TMP/loaded" ;;
  bootstrap) [ ! -e "$TMP/refuse" ] && touch "$TMP/loaded" ;;
esac
STUB
printf '#!/bin/sh\nexit 0\n' >"$TMP/bin/plutil"
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH"

fails=0
check() {
  if [ "$2" = "$3" ]; then echo "ok   $1"; else
    echo "FAIL $1: want [$2] got [$3]"
    fails=$((fails + 1))
  fi
}
label=com.technicalpickles.brined-almanac.mill-start
installed=$HOME/Library/LaunchAgents/$label.plist

"$here/install-mill-start" --print sb >"$TMP/out.plist"
check "--print writes and loads nothing" no \
  "$([ -e "$TMP/state" ] || [ -e "$HOME/Library" ] || [ -e "$TMP/launchctl" ] && echo yes || echo no)"
pl() { "$python" -c 'import plistlib, sys; print(eval("p" + sys.argv[2], {"p": plistlib.load(open(sys.argv[1], "rb"))}))' "$TMP/out.plist" "$1"; }
check label "$label" "$(pl '["Label"]')"
check "runs mill-start on the repository" "['$repo/scripts/mill-start', 'sb']" "$(pl '["ProgramArguments"]')"
check "every 30 minutes" 1800 "$(pl '["StartInterval"]')"
check "not at load" False "$(pl '.get("RunAtLoad", False)')"
check "PATH has Homebrew's orb" /opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin "$(pl '["EnvironmentVariables"]["PATH"]')"
check "HOME" "$HOME" "$(pl '["EnvironmentVariables"]["HOME"]')"
check "output and errors go to one log" "$TMP/state/mill-start.log $TMP/state/mill-start.log" \
  "$(pl '["StandardOutPath"]') $(pl '["StandardErrorPath"]')"

"$here/install-mill-start" sb >/dev/null
domain=gui/$(id -u)
check "installs what --print showed, and loads it" "same bootstrap $domain $installed" \
  "$(cmp -s "$TMP/out.plist" "$installed" && echo same) $(cat "$TMP/launchctl")"
: >"$TMP/launchctl"
"$here/install-mill-start" other >/dev/null
check "a second install replaces the first" "bootout $domain/$label bootstrap $domain $installed" \
  "$(tr '\n' ' ' <"$TMP/launchctl" | sed 's/ $//')"
check "and leaves one plist" "$label.plist" "$(ls -A "$HOME/Library/LaunchAgents")"
touch "$TMP/refuse"
rc=0
"$here/install-mill-start" sb >/dev/null 2>"$TMP/err" || rc=$?
check "a failed load fails, and says so" "1 yes" "$rc $(grep -q 'NOT loaded' "$TMP/err" && echo yes || echo no)"

for args in "" "--bogus" "--print" "sb other" "a/b" "a..b" "a." "<x>" "x;id"; do
  rc=0
  # shellcheck disable=SC2086 # the words are the arguments
  "$here/install-mill-start" $args >/dev/null 2>&1 || rc=$?
  check "refuses [$args]" 2 "$rc"
done

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "all passed"
