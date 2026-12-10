#!/usr/bin/env bash
set -euo pipefail

# Runs checks/almanac-awaiting once per scenario against .awaiting-<repo> files in a temp directory.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'chmod -R u+rw "$TMP"; rm -rf "$TMP"' EXIT

# 2026-11-11T12:00:00Z
export CHECK_NOW=1794398400
export ALMANAC_WORK_LOG_DIR="$TMP"
export ALMANAC_WORK_REPOS="brineworks pickleclaw"

# skift: `node show <ref> -o json` prints $TMP/nodes/<ref with # as _> as a node, or the not_found error
# the real one writes to stderr. `search <uuid>` prints $TMP/search/<uuid> (the real one prints {} for
# no match). SKIFT_RC makes every call fail the way an unreachable service does.
mkdir -p "$TMP/bin" "$TMP/nodes" "$TMP/search"
cat >"$TMP/bin/skift" <<STUB
#!/usr/bin/env bash
[ "\${SKIFT_RC:-0}" = 0 ] || { echo '{"code":"unavailable","message":"connection refused"}' >&2; exit "\$SKIFT_RC"; }
case \$1 in
  search) cat "$TMP/search/\$2" 2>/dev/null || echo '{}' ;;
  node)
    f="$TMP/nodes/\$(printf %s "\$3" | tr '#' '_')"
    if [ -f "\$f" ]; then
      printf '{"node":{"reference":"%s","status":"%s"}}\\n' "\$3" "\$(cat "\$f")"
    else
      echo '{"code":"not_found","message":"reference not found"}' >&2
      exit 1
    fi ;;
esac
STUB
chmod +x "$TMP/bin/skift"
export PATH="$TMP/bin:$PATH"
export ALMANAC_TASK_MAP="$TMP/map.json"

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

run_check() {
  rc=0
  out=$("$here/almanac-awaiting" 2>&1) || rc=$?
}

# awaiting <repo> [<number> <latest comment time> <hold task or ->]... writes the file the wrapper would.
awaiting() {
  local repo=$1
  shift
  local reports='[]'
  while [ $# -gt 0 ]; do
    reports=$(jq -c --argjson n "$1" --arg at "$2" --arg hold "$3" \
      '. + [{number: $n, url: "https://github.com/technicalpickles/x/issues/\($n)", latest_comment_at: $at,
             hold: (if $hold == "-" then null else $hold end)}]' <<<"$reports")
    shift 3
  done
  jq -n --arg repo "$repo" --argjson reports "$reports" \
    '{repo: $repo, checked_at: 1794310000, count: ($reports | length), reports: $reports}' >"$TMP/.awaiting-$repo"
}

reset() {
  rm -rf "$TMP"/.awaiting-* "$TMP"/nodes/* "$TMP"/search/* "$TMP/map.json"
  unset SKIFT_RC
}

# node <ref> <status> sets what skift reports for the node.
node() { printf '%s\n' "$2" >"$TMP/nodes/${1//#/_}"; }

reset
awaiting brineworks
awaiting pickleclaw
run_check
check "nothing waiting" "0 ALMANAC-AWAITING OK - brineworks 0 waiting; pickleclaw 0 waiting | brineworks=0 pickleclaw=0" "$rc $out"

awaiting brineworks 12 2026-11-10T09:00:00Z - 15 2026-11-11T09:30:00Z -
run_check
check "one repo waiting names issues and hours" \
  "1 ALMANAC-AWAITING WARNING - brineworks 2 waiting (#12 27h, #15 2h) | brineworks=2 pickleclaw=0" "$rc $out"

awaiting pickleclaw 4 2026-11-09T12:00:00Z -
run_check
check "both repos waiting" \
  "1 ALMANAC-AWAITING WARNING - brineworks 2 waiting (#12 27h, #15 2h); pickleclaw 1 waiting (#4 48h) | brineworks=2 pickleclaw=1" "$rc $out"

reset
awaiting brineworks
run_check
check "missing file is not an alert" "0 ALMANAC-AWAITING OK - brineworks 0 waiting; pickleclaw not reported yet | brineworks=0" "$rc $out"

reset
run_check
check "no files at all" "0 ALMANAC-AWAITING OK - brineworks not reported yet; pickleclaw not reported yet" "$rc $out"

awaiting brineworks 12 2026-11-11T13:00:00Z -
run_check
check "future comment clamps to 0h" "1 ALMANAC-AWAITING WARNING - brineworks 1 waiting (#12 0h) | brineworks=1" "$rc $out"

printf 'not json' >"$TMP/.awaiting-pickleclaw"
run_check
check "unreadable outranks waiting" "3 ALMANAC-AWAITING UNKNOWN - pickleclaw awaiting file unreadable | brineworks=1" "$rc $out"

printf '{"count": 2, "reports": []}' >"$TMP/.awaiting-pickleclaw"
run_check
check "count mismatch is unreadable" "3 ALMANAC-AWAITING UNKNOWN - pickleclaw awaiting file unreadable" "$rc ${out%% |*}"

# A report held on an open node waits on the node, not on Josh. A uuid reaches its node through
# the import map; a slug#N needs no map.
reset
H1=11111111-1111-1111-1111-111111111111
H2=22222222-2222-2222-2222-222222222222
H3=33333333-3333-3333-3333-333333333333
H4=44444444-4444-4444-4444-444444444444
printf '{"%s":"plug#1","%s":"plug#2","%s":"plug#3"}' $H1 $H2 $H3 >"$TMP/map.json"
node plug#1 open
node plug#2 open
node other.slug#9 open
awaiting brineworks 12 2026-11-10T09:00:00Z $H1 15 2026-11-11T09:30:00Z $H2
awaiting pickleclaw 4 2026-11-11T09:00:00Z other.slug#9
run_check
check "uuids via the map, and slug#N direct, held on open nodes is OK" \
  "0 ALMANAC-AWAITING OK - brineworks 0 waiting, 2 held; pickleclaw 0 waiting, 1 held | brineworks=0 pickleclaw=0" "$rc $out"

# Done or dropped releases the hold; a node or uuid skift can't place can't be trusted as a hold.
node plug#2 "done"
node other.slug#9 dropped
awaiting pickleclaw 4 2026-11-09T12:00:00Z $H4 7 2026-11-11T10:00:00Z - 8 2026-11-11T10:00:00Z other.slug#9 9 2026-11-11T10:00:00Z gone#1
run_check
check "done, dropped, unmapped and missing holds surface" \
  "1 ALMANAC-AWAITING WARNING - brineworks 1 waiting (#15 2h hold plug#2 done), 1 held; pickleclaw 4 waiting (#4 48h hold 44444444 not found, #7 2h, #8 2h hold other.slug#9 dropped, #9 2h hold gone#1 not found) | brineworks=1 pickleclaw=4" "$rc $out"

# skift search finds a node that carries the uuid, before the map is consulted.
reset
printf '{"items":[{"reference":"found#5","status":"open"}]}' >"$TMP/search/$H3"
node found#5 "done"
awaiting brineworks 12 2026-11-10T09:00:00Z $H3
awaiting pickleclaw
run_check
check "uuid found by search" "1 ALMANAC-AWAITING WARNING - brineworks 1 waiting (#12 27h hold found#5 done) | brineworks=1 pickleclaw=0" "$rc $out"

# An 8-character prefix resolves through the map.
reset
printf '{"%s":"plug#1"}' $H1 >"$TMP/map.json"
node plug#1 dropped
awaiting brineworks 12 2026-11-10T09:00:00Z ${H1:0:8}
awaiting pickleclaw
run_check
check "short uuid hold, dropped" "1 ALMANAC-AWAITING WARNING - brineworks 1 waiting (#12 27h hold plug#1 dropped) | brineworks=1 pickleclaw=0" "$rc $out"

# No map and no search hit: not found, surfaced.
rm "$TMP/map.json"
run_check
check "no map file" "1 ALMANAC-AWAITING WARNING - brineworks 1 waiting (#12 27h hold 11111111 not found) | brineworks=1 pickleclaw=0" "$rc $out"

# skift unreachable must not pass quietly, for a slug#N or a uuid.
export SKIFT_RC=1
awaiting brineworks 12 2026-11-10T09:00:00Z plug#1
run_check
check "skift failing on a slug#N is unknown" "3 ALMANAC-AWAITING UNKNOWN - brineworks skift lookup failed | pickleclaw=0" "$rc $out"
awaiting brineworks 12 2026-11-10T09:00:00Z $H1
run_check
check "skift failing on a uuid is unknown" "3 ALMANAC-AWAITING UNKNOWN - brineworks skift lookup failed | pickleclaw=0" "$rc $out"
unset SKIFT_RC

# No skift binary at all is unknown too.
export SKIFT_BIN=$TMP/nonexistent
awaiting brineworks 12 2026-11-10T09:00:00Z plug#1
run_check
check "missing skift binary is unknown" "3 ALMANAC-AWAITING UNKNOWN - brineworks skift lookup failed | pickleclaw=0" "$rc $out"
unset SKIFT_BIN

if [ "$fails" -ne 0 ]; then
  echo "$fails case(s) failed" >&2
  exit 1
fi
