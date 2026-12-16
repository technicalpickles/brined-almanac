#!/usr/bin/env bash
set -euo pipefail

# scripts/mill-start against a stub orb. What it sends to root in the VM runs here, with the directory
# the tick's unit reads moved to a temporary one and a stub systemctl, and scripts/budget-check then
# judges the file it left. Also the unit's own check that the time was sent just now.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/bin" "$TMP/vm"

unit=$here/../mill/vm/mill-tick@.service
budget_dir=$(sed -n 's/^Environment=ALMANAC_BUDGET_TRANSCRIPTS=//p' "$unit")

# Both stubs take what they answer from $CASE, the directory of the case being tested.
cat >"$TMP/bin/orb" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"\$CASE/calls"
case "\$1" in
  status) exit "\$(cat "\$CASE/status")" ;;
  list) cat "\$CASE/list" ;;
  -m)
    [ ! -e "\$CASE/vm-broken" ] || { echo "connection refused" >&2; exit 1; }
    sed "s|$budget_dir|\$CASE/budget|" | PATH="$TMP/vm:\$PATH" bash "\${@:6}" ;;
  *) exit 64 ;;
esac
STUB
cat >"$TMP/vm/systemctl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$CASE/started"
[ ! -e "$CASE/no-unit" ] || { echo "Unit not found." >&2; exit 5; }
STUB
# The VM has GNU touch. macOS's has no "-d @<time>".
if ! touch -d @1 "$TMP/probe" 2>/dev/null; then
  cat >"$TMP/vm/touch" <<'STUB'
#!/usr/bin/env python3
import os, sys
_, flag, when, path = sys.argv
assert flag == "-d" and when[0] == "@"
open(path, "a").close()
os.utime(path, (int(when[1:]),) * 2)
STUB
  chmod +x "$TMP/vm/touch"
fi
chmod +x "$TMP/bin/orb" "$TMP/vm/systemctl"
export PATH="$TMP/bin:$PATH"

fails=0
check() {
  if [ "$2" = "$3" ]; then echo "ok   $1"; else
    echo "FAIL $1: want [$2] got [$3]"
    fails=$((fails + 1))
  fi
}
now=$(date +%s)
# transcript <path under projects> <time>
transcript() {
  mkdir -p "$(dirname "$CASE/projects/$1")"
  python3 -c 'import os, sys; open(sys.argv[1], "w").write("secret words"); os.utime(sys.argv[1], (int(sys.argv[2]),) * 2)' \
    "$CASE/projects/$1" "$2"
}
# A new case: a VM that runs and has had no time sent, and a Mac with no transcripts directory.
bare() {
  CASE=$(mktemp -d "$TMP/case.XXXXXX")
  export CASE
  echo 0 >"$CASE/status"
  printf 'other-vm running\nmill-runner running ubuntu noble arm64\n' >"$CASE/list"
}
# The same, with two transcripts, the newest 40 minutes old.
new() {
  bare
  transcript a/old.jsonl $((now - 9000))
  transcript b/sub/new.jsonl $((now - 2400))
  transcript b/newer-but-no-transcript.txt "$now"
}
run() {
  : >"$CASE/calls"
  : >"$CASE/started"
  rc=0
  "$here/mill-start" --transcripts "$CASE/projects" "$@" >"$CASE/out" 2>"$CASE/err" || rc=$?
}
lines() { wc -l <"$CASE/$1" | tr -d ' '; }
says() { if grep -qF -- "$1" "$CASE/$2"; then echo yes; else echo no; fi; }
idle() {
  "$here/budget-check" --transcripts "$CASE/budget" \
    --now "$(python3 -c 'import datetime, sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).isoformat())' "$now")" \
    | sed 's/.*"idle_minutes": \([0-9.]*\).*/\1/'
}

new
run sb
check "sends the newest time and starts the repository's tick" "0 start --no-block mill-tick@sb.service" \
  "$rc $(cat "$CASE/started")"
check "as root in mill-runner, with the time and the name as arguments" \
  "-m mill-runner -u root bash -s -- $((now - 2400)) sb" "$(grep '^-m' "$CASE/calls")"
check "the file is empty" "mac.jsonl 0" "$(ls "$CASE/budget") $(wc -c <"$CASE/budget/mac.jsonl" | tr -d ' ')"
check "the budget rule reads it, in the directory the unit names, as the Mac's idle time" 40.0 "$(idle)"
check "says what it did" yes "$(says "asked systemd to start mill-tick@sb.service" out)"
transcript c/now.jsonl $((now - 60))
run sb
check "a later send replaces the time" 1.0 "$(idle)"

new
run --dry-run sb
check "--dry-run says the time and calls no orb" "0 yes 0" \
  "$rc $(says "would send transcript time $((now - 2400))" out) $(lines calls)"

# refused <name> <what stderr says>: exit 1, the reason on stderr, and nothing run in the VM.
refused() { check "$1: no tick, and it says so" "1 yes no" "$rc $(says "$2" err) $(says "-m mill-runner" calls)"; }

bare
run sb
refused "no transcripts directory" "FAILED to start mill-tick@sb.service: no transcripts"
bare
mkdir "$CASE/projects"
run sb
refused "no transcripts in it" "no transcripts"
bare
transcript a/b.jsonl 0
run sb
refused "a transcript with no real time" "is in the future or not a time"
new
transcript c/d.jsonl $((now + 7200))
run sb
refused "a transcript from the future" "is in the future or not a time"
if [ "$(id -u)" != 0 ]; then
  new
  chmod 000 "$CASE/projects/b"
  run sb
  chmod 755 "$CASE/projects/b"
  refused "a directory it can't read, which might hold the newest" "could not read the transcripts"
fi

new
echo 1 >"$CASE/status"
run sb
refused "OrbStack not running" "OrbStack isn't running"
new
echo "mill-runner stopped ubuntu" >"$CASE/list"
run sb
refused "a stopped VM" "the VM mill-runner is stopped"
new
echo "mill-runner-2 running" >"$CASE/list"
run sb
refused "no such VM" "the VM mill-runner is missing"

new
touch "$CASE/vm-broken"
run sb
check "an unreachable VM: no tick, and it says so" "1 yes 0" "$rc $(says "connection refused" err) $(lines started)"
new
touch "$CASE/no-unit"
run sb
check "systemd refuses the start: it says so" "1 yes" "$rc $(says "Unit not found." err)"

new
# shellcheck disable=SC2016 # a name with a command in it, not a command
for name in "x;id" "a/b" ".." "x y" 'x$(id)' "" $'sb\nid' $'sb\n' "--nope"; do
  run "$name"
  check "refuses the repository name [${name//$'\n'/\\n}]" "2 0" "$rc $(lines calls)"
done

# The unit's ExecStartPre= that checks the time, run as systemd would, on this case's directory. "$$"
# is systemd's "$".
# pre <minutes>: ok when the tick may start, with that many minutes as the limit
pre() {
  local line
  line=$(sed -n '/ -cmin /s/^ExecStartPre=//p' "$unit" | sed "s|[\$][\$]|\$|g; s|$budget_dir|$CASE/budget|; s|-cmin -5|-cmin -$1|")
  [ -n "$line" ] || { echo "no ExecStartPre"; return; }
  if eval "$line" >/dev/null 2>&1; then echo ok; else echo refused; fi
}
new
check "the unit takes a time for 5 minutes" 1 "$(grep -c '^ExecStartPre=.* -cmin -5)' "$unit")"
check "the unit refuses to start with no time sent" refused "$(pre 5)"
run sb
check "the unit takes a time just sent, however old the time" ok "$(pre 5)"
# No test can set a change time, so this moves the limit instead. macOS's find counts an age of no
# seconds as less than no minutes.
sleep 1
check "the unit refuses a time sent longer ago than its limit" refused "$(pre 0)"

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "all passed"
