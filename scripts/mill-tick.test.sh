#!/usr/bin/env bash
set -euo pipefail

# Runs a copy of scripts/mill-tick in a temp checkout with stub budget-check, mill and skift, a token
# where root's unit would deliver it, and fixture tiers.toml files. The stubs record what they were called with, so each
# case checks the decision and also what reached argv, the environment and the logs.
#
# The stub mill refuses the arguments real mill refuses. The last section builds real mill at the
# commit below and holds the stub, and the tick's own command, against it. Real mill only ever sees
# sockets that don't exist. Without Go or a network that section is skipped, and says so loudly.
MILL_COMMIT=2a5fd66

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$here/.." && pwd)
TMP=$(cd "$(mktemp -d)" && pwd -P)
cleanup() {
  local pid
  for pid in $(cat "$TMP/pids" 2>/dev/null || true); do kill -KILL "$pid" 2>/dev/null || true; done
  rm -rf "$TMP"
}
trap cleanup EXIT

R=$TMP/repo
mkdir -p "$R/scripts" "$TMP/bin"
cp "$repo_root/budget.toml" "$R/budget.toml"
TOKEN=ghs_stubtokenvalue
ADDRESS=http://skift.test:7777
export ALMANAC_MILL_LOG_DIR=$TMP/log ALMANAC_BUDGET_TRANSCRIPTS=$TMP/transcripts
export MILL_SIDECAR=$TMP/sidecar.js SKIFT_ADDRESS=$ADDRESS CREDENTIALS_DIRECTORY=$TMP/creds
unset SKIFT_SOCKET SKIFT_CONFIG SKIFT_PROJECT
mkdir -p "$ALMANAC_BUDGET_TRANSCRIPTS"
: >"$MILL_SIDECAR"

cat >"$R/scripts/budget-check" <<STUB
#!/usr/bin/env bash
echo "budget-check \$*" >>"$TMP/calls"
if [ -e "$TMP/budget-rc" ]; then echo "boom" >&2; exit "\$(cat "$TMP/budget-rc")"; fi
if [ -e "$TMP/budget-says" ]; then cat "$TMP/budget-says"; exit 0; fi
echo '{"decision":"run","window":"07-24","idle_minutes_required":30,"idle_minutes":90,"reason":"idle 90m"}'
STUB
# worker-does holds Python for mill to run once its arguments pass. step() starts a child the way
# mill starts a step: in a process group of its own.
cat >"$TMP/bin/mill" <<STUB
#!/usr/bin/env python3
import os, signal, subprocess, sys, time
from pathlib import Path
TMP = Path("$TMP")
STUB
cat >>"$TMP/bin/mill" <<'STUB'
VALUED = {"--project", "--workflow", "--workflow-dir", "--origin", "--skift-socket", "--skift-address", "--socket",
          "--env-mode"}
SWITCHES = {"--no-ask", "--dry-run"}

def die(why):
    sys.exit(f"mill: {why}")

args, flags, nodes = sys.argv[1:], {}, []
# How the node's run stands in mill's ledger, as the exit status of a followed log.
if args[:1] == ["logs"]:
    if args[1:] != ["alpha#3", "--follow", "--tail", "1"]:
        die("not a read the tick makes")
    sys.exit(int((TMP / "mill-logs-rc").read_text()))
if not args or args.pop(0) != "run":
    die("unknown command")
while args:
    arg = args.pop(0)
    if not arg.startswith("-"):
        nodes.append(arg)
        continue
    name, eq, value = arg.partition("=")
    if name in VALUED:
        if not eq and not args:
            die(f"flag needs an argument: {name}")
        flags[name] = value if eq else args.pop(0)
    elif name in SWITCHES and not eq:
        flags[name] = True
    else:
        die(f"unknown flag: {name}")
if len(nodes) != 1:
    die(f"accepts 1 arg(s), received {len(nodes)}")
if "--dry-run" in flags:
    (TMP / "dry-run-argv").write_text("\n".join(sys.argv[1:]))
    (TMP / "dry-run-env").write_text("\n".join(os.environ))
    if (TMP / "mill-dry-run-hangs").exists():
        (TMP / "dry-running").touch()
        time.sleep(60)
    if (TMP / "mill-dry-run-fails").exists():
        die("workflow dependency-alerts is not pushed")
    sys.exit(0)
if not (flags.get("--project") or os.environ.get("SKIFT_PROJECT")):
    die("mill run: a skift project is required; pass --project or set SKIFT_PROJECT")
if flags.get("--env-mode", "inherit") not in ("inherit", "strict"):
    die("not an environment mode: inherit or strict")
if os.environ.get("MILL_STUB_PARSE_ONLY"):
    sys.exit(0)
if not (Path(flags.get("--workflow-dir", "/nonexistent")) / "scripts" / "clean-tree").exists():
    die("step clean-tree: scripts/clean-tree not found")  # real mill gets this far before it says so

def step(code):
    child = subprocess.Popen([sys.executable, "-c", code], process_group=0)
    with open(TMP / "pids", "a") as f:
        f.write(f"{child.pid}\n")
    return child

IGNORE = "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); "
creds = Path(os.environ["CREDENTIALS_DIRECTORY"])
token = creds / "forge-token"
(TMP / "pids").write_text(f"{os.getpid()}\n")
(TMP / "worker-argv").write_text("\n".join(sys.argv[1:]) + "\n")
(TMP / "worker-env").write_text("".join(f"{k}={v}\n" for k, v in os.environ.items()))
(TMP / "worker-token").write_text(token.read_text())
(TMP / "worker-file").write_text(str(token))
(TMP / "worker-stdin").write_text("null" if os.fstat(0).st_rdev == os.stat("/dev/null").st_rdev else "other")
if (TMP / "worker-does").exists():
    exec((TMP / "worker-does").read_text())
STUB
# It answers only when it is asked the way mill asks: at mill's address, with no socket, project or
# configuration file in the way. `node show` gives the listed node before mill ran, and after.json
# after it.
cat >"$TMP/bin/skift" <<STUB
#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
TMP = Path("$TMP")
STUB
cat >>"$TMP/bin/skift" <<'STUB'
args = sys.argv[1:]
with open(TMP / "skift-calls", "a") as f:
    f.write(" ".join(args) + "\n")
env = os.environ
if env.get("SKIFT_ADDRESS") != "http://skift.test:7777" or "SKIFT_SOCKET" in env or "SKIFT_PROJECT" in env \
        or json.loads(Path(env.get("SKIFT_CONFIG", "/nonexistent")).read_text()) != {}:
    sys.exit("skift stub: that is not the server mill talks to")
if (TMP / "skift-fails").exists() and " ".join(args[:2]) in (TMP / "skift-fails").read_text():
    sys.exit('{"code":"unavailable"}')

def load(name):
    return json.loads((TMP / name).read_text())

def value(flag):
    return [args[i + 1] for i, a in enumerate(args) if a == flag]

def page(key, items, **more):
    print(json.dumps({**({key: items} if items else {}), **more}))

raw = TMP / f"raw-{args[1]}-{args[0]}"
if raw.exists() and (args[0] != "node" or args[1] != "list" or "-l" in args):
    print(raw.read_text())
elif args[:2] == ["project", "list"]:
    page("projects", load("projects.json"))
elif args[:2] == ["node", "list"] and value("-l") == ["almanac"]:
    token = value("--page-token")
    pages = sorted(TMP.glob("page*.json"))
    n = int(token[0]) if token else 0
    page("nodes", json.loads(pages[n].read_text()), **({"next_page_token": str(n + 1)} if n + 1 < len(pages) else {}))
elif args[:2] == ["node", "list"] and value("-l") == ["mill-ready"] and value("--status") == ["open"]:
    page("nodes", load("marked.json"))
elif args[:2] == ["node", "list"] and value("-p") and value("--status") == ["open"]:
    page("nodes", [n for n in load("others.json") if n["reference"].split("#")[0] in value("-p")])
elif args[:2] == ["node", "show"]:
    if (TMP / "worker-argv").exists():
        print(json.dumps({"node": load("after.json")}))
    elif (TMP / "seen.json").exists():
        print(json.dumps({"node": load("seen.json")}))
    else:
        print(json.dumps({"node": next(n for n in load("page1.json") + load("marked.json") if n["reference"] == args[2])}))
else:
    print("skift stub: not a read the tick makes:", *args, file=sys.stderr)
    sys.exit(9)
STUB
chmod +x "$R/scripts"/* "$TMP/bin"/*
# python3 itself, not a version manager's shim for it: a shim adds to PATH on the way.
ln -s "$(python3 -c 'import sys; print(sys.executable)')" "$TMP/bin/python3"
export PATH="$TMP/bin:$PATH"
tick="$R/scripts/mill-tick"

fails=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1: $2"; fails=$((fails + 1)); }
check() { # check NAME WANT GOT
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "want [$2] got [$3]"; fi
}
has() { # has NAME FILE PATTERN: the file contains the fixed string
  if grep -qF -- "$3" "$2"; then pass "$1"; else fail "$1" "[$3] not in $2:"; sed 's/^/     /' "$2" || true; fi
}
lacks() {
  if grep -qF -- "$3" "$2"; then fail "$1" "[$3] found in $2"; else pass "$1"; fi
}
there() { [ -e "$1" ] && echo yes || echo no; }
runs() { ticks 'map(select(.event == "start")) | length' 2>/dev/null || echo 0; }
await() { # await FILE: until it exists
  local _
  for _ in $(seq 200); do [ -e "$1" ] && return; sleep 0.1; done
  fail "await" "$1 never appeared"
}
running() { # running: how many of the processes mill started are still running
  local pid state n=0
  while read -r pid; do
    state=$(ps -o stat= -p "$pid" 2>/dev/null || true)
    case $state in "" | Z*) ;; *) n=$((n + 1)) ;; esac
  done <"$TMP/pids"
  echo "$n"
}

# limits NAME=VALUE...: the script under test, with other limits than the real ones.
limits() {
  local pair
  for pair in "$@"; do
    grep -q "^${pair%%=*} = " "$tick" || { echo "no limit ${pair%%=*} in mill-tick"; exit 1; }
    sed "s/^${pair%%=*} = .*/${pair%%=*} = ${pair#*=}/" "$tick" >"$TMP/edited"
    cat "$TMP/edited" >"$tick"
  done
}

reset() {
  local pid
  for pid in $(cat "$TMP/pids" 2>/dev/null || true); do kill -KILL "$pid" 2>/dev/null || true; done
  rm -rf "$TMP/log" "$R/local" "$R/mill"
  rm -rf "$TMP/creds"
  rm -f "$TMP"/{calls,skift-calls,pids,dry-running,out,err} "$TMP"/{worker,budget,raw,dry-run,mill}-* \
    "$TMP"/{skift-fails,page2.json,page3.json,seen.json,step-up,overlap}
  # Where root's unit delivers the token: mill-token@<repo>.service.
  mkdir -p "$TMP/creds"
  echo "$TOKEN" >"$TMP/creds/forge-token"
  cp "$here/mill-tick" "$tick"
  : >"$TMP/calls"
  : >"$TMP/skift-calls"
  echo '[]' >"$TMP/page1.json"
  echo '[]' >"$TMP/others.json"
  echo '[]' >"$TMP/marked.json"
  echo '{"status": "done"}' >"$TMP/after.json"
  cat >"$TMP/projects.json" <<'JSON'
[{"slug": "alpha", "vcs_url": "https://github.com/technicalpickles/alpha"},
 {"slug": "alpha.web", "vcs_url": "git@github.com:technicalpickles/alpha.git"},
 {"slug": "beta", "vcs_url": "https://github.com/technicalpickles/beta.git"},
 {"slug": "gamma", "vcs_url": "ssh://git@github.com/technicalpickles/gamma.git"},
 {"slug": "zeta", "vcs_url": "https://github.com/technicalpickles/zeta"},
 {"slug": "delta", "vcs_url": "https://github.com/otherowner/delta"},
 {"slug": "notes"}]
JSON
  cat >"$R/tiers.toml" <<'TOML'
[[repo]]
name = "technicalpickles/alpha"
tiers = ["active"]
fair_game = ["mill"]
untrusted_input = ["mill"]

[[repo]]
name = "technicalpickles/beta"
tiers = ["active"]
fair_game = ["mill"]

[[repo]]
name = "technicalpickles/gamma"
tiers = ["active"]
TOML
  mkdir -p "$R/mill/workflows/dependency-alerts/scripts"
  cp "$repo_root/mill/skift.json" "$R/mill/"
  printf '#!/bin/sh\n' >"$R/mill/workflows/dependency-alerts/scripts/clean-tree"
  chmod +x "$R/mill/workflows/dependency-alerts/scripts/clean-tree"
  cat >"$R/mill/workflows/dependency-alerts/workflow.yaml" <<'YAML'
name: dependency-alerts
steps:
  - name: fix-alerts
    kind: skill
    timeout: 2h
  - name: clean-tree
    kind: check
    check:
      command:
        - scripts/clean-tree
    timeout: 2m
  - name: merge-decision
    kind: gate
    timeout: 168h
YAML
  mkdir -p "$R/mill/workflows/gated-quick-fix"
  cp -R "$R/mill/workflows/dependency-alerts/." "$R/mill/workflows/gated-quick-fix"
}

# node N REPO READY [LABEL...]: a security-alerts finding, with a ULID-shaped id that sorts by N.
# as FILTER: the same, changed by a jq filter.
node() {
  local n=$1 repo=$2 ready=$3 labels
  shift 3
  labels=$(printf '%s\n' almanac "$@" | jq -R . | jq -sc .)
  jq -nc --arg id "$(printf '01M9%022d' "$n")" --arg ref "${repo##*/}#$n" --arg title "security-alerts: 2 overdue on $repo (2 high)" \
    --argjson ready "$ready" --argjson labels "$labels" \
    '{id: $id, number: "1", title: $title, status: "open", labels: $labels, reference: $ref} + if $ready then {ready: true} else {} end'
}
as() { jq -c "$1"; }
nodes() { jq -sc . >"$TMP/page1.json"; }
alpha() { node 3 technicalpickles/alpha true | nodes; }
does() { cat >"$TMP/worker-does"; }

try() { rc=0; "$tick" "$@" >"$TMP/out" 2>"$TMP/err" || rc=$?; }
ticks() { jq -rs "$1" "$ALMANAC_MILL_LOG_DIR/ticks.jsonl"; }
refused() { # refused NAME REASON: a dry run takes nothing and gives the reason
  try
  check "$1-exits-clean" "0" "$rc"
  has "$1" "$TMP/out" "$2"
  lacks "$1-takes-nothing" "$TMP/out" "decision: take"
}
stopped() { # stopped NAME REASON: --run is an error that started nothing, and is logged
  try --run --repo alpha
  check "$1-is-an-error" "1" "$rc"
  has "$1-says-why" "$TMP/err" "$2"
  check "$1-starts-no-mill" "no" "$(there "$TMP/worker-argv")"
}

# The committed tiers.toml declares only sb fair game, takes no untrusted input, and parses.
check "committed-declares-only-sb-fair-game" "technicalpickles/sb" \
  "$(awk -F'"' '/^name = /{n=$2} /^[[:space:]]*fair_game/{print n}' "$repo_root/tiers.toml")"
check "committed-declares-no-untrusted-input" "0" "$(grep -c '^[[:space:]]*untrusted_input' "$repo_root/tiers.toml" || true)"
reset
alpha
cp "$repo_root/tiers.toml" "$R/tiers.toml"
refused "committed-tiers-refuse" "not declared fair game"

# --- usage --------------------------------------------------------------------------------------
reset
alpha
try --run --repo alpha --now 2026-12-15T03:00:00Z
check "now-with-run-is-a-usage-error" "2" "$rc"
check "now-with-run-does-nothing" "no 0" "$(there "$TMP/log") $(wc -l <"$TMP/calls" | tr -d ' ')"
try --run --repo alpha --now ""
check "empty-now-with-run-is-a-usage-error" "2" "$rc"
try --now 2026-12-15T03:00:00Z
check "now-reaches-the-budget-rule" "budget-check --config $R/budget.toml --transcripts $TMP/transcripts --now 2026-12-15T03:00:00Z" "$(cat "$TMP/calls")"
# The token reaches one repository, so a run names it.
for args in "--run" "--run --repo technicalpickles/alpha" "--run --repo Alpha" "--repo a/b" "--run --repo="; do
  reset
  alpha
  # shellcheck disable=SC2086 # the words are the arguments
  try $args
  check "usage [$args]" "2 no 0" "$rc $(there "$TMP/log") $(wc -l <"$TMP/calls" | tr -d ' ')"
done

# --- skift by address -----------------------------------------------------------------------------
# Every read goes to $SKIFT_ADDRESS. The stub skift refuses any other way of asking, a socket, a
# project or a configuration file of the account's included.
reset
alpha
mkdir -p "$TMP/home-config"
echo '{"project": "beta", "address": "http://elsewhere.test"}' >"$TMP/home-config/config.json"
SKIFT_SOCKET=/run/skift/skift.sock SKIFT_PROJECT=beta SKIFT_CONFIG=$TMP/home-config/config.json try --run --repo alpha
check "skift-by-address-runs" "0" "$rc"
check "every-skift-read-was-answered" "0" "$(grep -c . "$TMP/err" || true)"
check "the-tick-read-skift" "yes" "$([ "$(wc -l <"$TMP/skift-calls")" -ge 4 ] && echo yes || echo no)"
for address in "" unix:///run/skift/skift.sock /run/skift/skift.sock http://skift.test:7777/v1 http://user:pw@skift.test \
  "http://skift.test?x" "http://skift.test#x" ftp://skift.test "http://skift.test:7777 "; do
  for mode in "" --run; do
    reset
    alpha
    # shellcheck disable=SC2086 # the words are the arguments
    SKIFT_ADDRESS=$address try $mode ${mode:+--repo alpha}
    check "bad-address [$address] [$mode]" "1 0 no" "$rc $(wc -l <"$TMP/skift-calls" | tr -d ' ') $(there "$TMP/worker-argv")"
    has "bad-address-says-why [$address] [$mode]" "$TMP/err" "SKIFT_ADDRESS must be skift's address"
    lacks "bad-address-is-not-repeated [$address] [$mode]" "$TMP/err" "pw@"
  done
done
check "bad-address-is-logged" "error" "$(ticks '.[-1].decision')"
reset
alpha
unset SKIFT_ADDRESS
stopped "no-address" "SKIFT_ADDRESS must be skift's address"
export SKIFT_ADDRESS=$ADDRESS

# --- budget -------------------------------------------------------------------------------------
reset
echo '{"decision":"skip","idle_minutes":2,"reason":"a transcript was written 2m ago"}' >"$TMP/budget-says"
alpha
try --run --repo alpha
check "budget-skip-exits-clean" "0" "$rc"
has "budget-skip-says-why" "$TMP/out" "a transcript was written 2m ago"
check "budget-skip-never-reads-skift" "0" "$(wc -l <"$TMP/skift-calls" | tr -d ' ')"
check "budget-skip-is-logged" "skip a transcript was written 2m ago" "$(ticks '.[-1] | "\(.decision) \(.reason)"')"

reset
alpha
echo 2 >"$TMP/budget-rc"
stopped "budget-error" "budget-check failed (rc=2): boom"
check "budget-error-never-reads-skift" "0" "$(wc -l <"$TMP/skift-calls" | tr -d ' ')"
check "budget-error-is-logged" "run error budget-check failed (rc=2): boom" "$(ticks '.[-1] | "\(.mode) \(.decision) \(.reason)"')"

for said in 'not json' '{"decision":"maybe","idle_minutes":90,"reason":"x"}' '{"decision":"run","reason":"x"}' \
  '{"decision":"run","idle_minutes":90,"reason":3}' '[]'; do
  reset
  alpha
  echo "$said" >"$TMP/budget-says"
  stopped "budget-says [$said]" "budget-check printed something that is not a decision"
done

# The real budget-check reads a missing or empty transcripts directory as idle. The tick does not.
for transcripts in "$TMP/transcripts" "$TMP/no-such-directory"; do
  reset
  alpha
  cp "$here/budget-check" "$TMP/real-budget-check"
  cat >"$TMP/edited" <<STUB
#!/usr/bin/env bash
exec "$TMP/real-budget-check" "\$@" --now 2026-12-15T03:00:00-05:00
STUB
  cp "$R/scripts/budget-check" "$TMP/stub-budget-check"
  cat "$TMP/edited" >"$R/scripts/budget-check"
  ALMANAC_BUDGET_TRANSCRIPTS=$transcripts stopped "no-transcripts [${transcripts##*/}]" "no transcripts under $transcripts"
  cat "$TMP/stub-budget-check" >"$R/scripts/budget-check"
done

# --- refusals -----------------------------------------------------------------------------------
reset
node 1 technicalpickles/gamma true | nodes
refused "undeclared-repo" "refused  technicalpickles/gamma gamma#1: not declared fair game for mill in tiers.toml"
has "nothing-to-take" "$TMP/out" "decision: nothing to take (1 repositories with findings, none eligible)"
check "nothing-to-take-is-logged" "dry-run none gamma#1 false" "$(ticks '.[-1] | "\(.mode) \(.decision) \(.repositories[0].node) \(.repositories[0].ok)"')"

reset
node 1 technicalpickles/unlisted true | nodes
refused "repo-absent-from-tiers" "not declared fair game"

reset
node 1 technicalpickles/alpha true mine | nodes
refused "mine" "refused  technicalpickles/alpha alpha#1: alpha#1 is labelled mine"

reset
node 1 technicalpickles/beta true untrusted-input | nodes
refused "untrusted-label" "untrusted input: the node carries the untrusted-input label"

reset
node 1 technicalpickles/beta true | nodes
refused "unlabelled-finding-is-still-untrusted" "from before the label existed"

reset
node 1 technicalpickles/alpha false | nodes
refused "unready" "alpha#1 is not ready: leased or blocked"

reset
node 1 technicalpickles/alpha true | as '.ready = "yes"' | nodes
refused "ready-that-is-not-true" "alpha#1 is not ready"

reset
node 1 technicalpickles/alpha false | as '.held = true' | nodes
refused "held" "alpha#1 is held"

# The newest finding stands for its repository, and any open one can refuse it.
reset
{ node 1 technicalpickles/alpha false; node 2 technicalpickles/alpha true; } | nodes
refused "older-finding-leased" "alpha#2: alpha#1 is not ready"

reset
{ node 1 technicalpickles/alpha false | as '.held = true'; node 2 technicalpickles/alpha true; } | nodes
refused "older-finding-held" "alpha#2: alpha#1 is held"

reset
{ node 1 technicalpickles/alpha true mine; node 2 technicalpickles/alpha true; } | nodes
refused "older-finding-mine" "alpha#2: alpha#1 is labelled mine"

reset
{ node 1 technicalpickles/alpha true; node 2 technicalpickles/alpha false; } | nodes
refused "newest-finding-leased" "alpha#2: alpha#2 is not ready"

reset
{ node 1 technicalpickles/alpha true; node 2 technicalpickles/alpha true mine; } | nodes
refused "newest-finding-mine" "alpha#2: alpha#2 is labelled mine"

# The id says which finding is newest. References sort another way.
reset
{ node 9 technicalpickles/alpha true | as '.reference = "alpha#10"'; node 3 technicalpickles/alpha true | as '.reference = "alpha#9"'; } | nodes
try
has "newest-is-by-id-not-reference" "$TMP/out" "decision: take alpha#10"

for status in 'done' dropped; do
  reset
  { node 1 technicalpickles/alpha true; node 2 technicalpickles/alpha false | as ".status = \"$status\""; } | nodes
  refused "newest-finding-$status" "alpha#2: the newest finding is $status, and it supersedes the older open ones"
done

reset
{ node 1 technicalpickles/alpha false mine | as '.status = "done"'; node 2 technicalpickles/alpha true; } | nodes
try
has "older-closed-finding-does-not-matter" "$TMP/out" "decision: take alpha#2"
lacks "older-closed-finding-is-not-counted" "$TMP/out" "superseded"

reset
node 1 technicalpickles/alpha false | as '.status = "done"' | nodes
try
has "only-closed-findings-need-no-verdict" "$TMP/out" "decision: nothing to take (0 repositories"

# One worker per repository: any claimed node, in any project that delivers to it.
for ref in alpha#40 alpha.web#2; do
  reset
  alpha
  jq -nc --arg ref "$ref" '[{reference: "alpha#39", status: "open", ready: true}, {reference: $ref, status: "open", claimed: true}]' >"$TMP/others.json"
  refused "claimed-node-in-the-repository [$ref]" "alpha#3: a worker has $ref, in the same repository"
done

# However the other project spells the address of the same repository.
for url in https://github.com/technicalpickles/alpha/ https://github.com/TechnicalPickles/Alpha.git \
  http://github.com/technicalpickles/alpha https://user@github.com/technicalpickles/alpha.git/ \
  ssh://git@github.com:22/technicalpickles/alpha.git git@ssh.github.com:technicalpickles/alpha; do
  reset
  alpha
  jq -c --arg url "$url" 'map(if .slug == "alpha.web" then .vcs_url = $url else . end)' "$TMP/projects.json" >"$TMP/edited"
  cp "$TMP/edited" "$TMP/projects.json"
  echo '[{"reference": "alpha.web#2", "status": "open", "claimed": true}]' >"$TMP/others.json"
  refused "claimed-node-behind-another-spelling [$url]" "a worker has alpha.web#2, in the same repository"
done

reset
alpha
jq -c '. + [{slug: "longer", vcs_url: "https://github.com/technicalpickles/not-alpha"}, {slug: "forked", vcs_url: "https://github.com/nottechnicalpickles/alpha"}]' \
  "$TMP/projects.json" >"$TMP/edited"
cp "$TMP/edited" "$TMP/projects.json"
echo '[{"reference": "longer#1", "status": "open", "claimed": true}, {"reference": "forked#1", "status": "open", "claimed": true}]' >"$TMP/others.json"
try
has "a-repository-with-a-similar-name-does-not-matter" "$TMP/out" "decision: take alpha#3"

reset
alpha
echo '[{"reference": "beta#1", "status": "open", "claimed": true}, {"reference": "alpha#5", "status": "open"}]' >"$TMP/others.json"
try
has "claimed-node-elsewhere-does-not-matter" "$TMP/out" "decision: take alpha#3"

# The title picks the repository mill clones, and the project the one it delivers to.
reset
node 1 technicalpickles/alpha true | as '.reference = "beta#1"' | nodes
refused "title-and-project-disagree" "beta#1 is in another project than the repository its title names"

reset
{ node 1 technicalpickles/alpha true | as '.reference = "beta#1"'; node 2 technicalpickles/alpha true; } | nodes
refused "older-title-and-project-disagree" "beta#1 is in another project"

for url in '"https://github.com/technicalpickles/beta"' '"https://example.com/technicalpickles/alpha"' \
  '"https://github.com/technicalpickles/alpha\n"' '"https://github.com/technicalpickles/alpha/tree"' \
  '"https://github.com/technicalpickles/alpha/"' null 7; do
  reset
  alpha
  echo "[{\"slug\": \"alpha\", \"vcs_url\": $url}]" >"$TMP/projects.json"
  refused "project-delivers-elsewhere [$url]" "skift project alpha does not deliver to this repository"
done

reset
cat >>"$R/tiers.toml" <<'TOML'
[[repo]]
name = "otherowner/delta"
tiers = ["active"]
fair_game = ["mill"]
untrusted_input = ["mill"]
TOML
node 3 otherowner/delta true | nodes
refused "other-owner" "installed for technicalpickles only"

# --- what skift prints --------------------------------------------------------------------------
# Titles are data: only the exact almanac title counts, and nothing runs.
reset
{
  # shellcheck disable=SC2016 # the $( ) must not expand
  for title in 'security-alerts: 1 overdue on technicalpickles/$(touch PWNED) (1 high)' \
    'security-alerts: 1 overdue on technicalpickles/alpha (1 high); rm -rf' \
    'x security-alerts: 1 overdue on technicalpickles/alpha (1 high)' \
    $'security-alerts: 1 overdue on technicalpickles/alpha (1 high)\n'; do
    node 1 technicalpickles/alpha true | jq -c --arg t "$title" '.title = $t'
  done
  node 1 technicalpickles/alpha true | as '.labels = ["other"]'
  node 1 technicalpickles/alpha true | as 'del(.labels)'
  node 1 technicalpickles/alpha true | as '.title = 7'
} | nodes
try --run --repo alpha
check "other-titles-exit-clean" "0" "$rc"
has "other-titles-are-not-findings" "$TMP/out" "decision: nothing to take (0 repositories"
check "other-titles-run-nothing" "no no" "$(there "$R/PWNED") $(there PWNED)"

# A finding that is not the shape of a node stops the tick, so it can't hide behind an older one.
for broken in '.id = "lowercase-not-a-ulid"' '.id += "\n"' 'del(.id)' '.reference = "alpha#1; touch PWNED"' \
  '.reference += "\n"' 'del(.reference)' '.status = "odd"' 'del(.status)' '.labels = "almanac"'; do
  reset
  { node 1 technicalpickles/alpha true; node 2 technicalpickles/alpha true | as "$broken"; } | nodes
  stopped "malformed-finding [$broken]" "skift returned a malformed finding for technicalpickles/alpha"
done

for printed in 'not json' '[]' '{"nodes": null}' '{"nodes": {}}' '{"nodes": ["alpha#3"]}' '{"code": "unavailable"}' \
  '{"next_page_token": "1"}' '{"nodes": [], "next_page_token": 1}'; do
  reset
  alpha
  echo "$printed" >"$TMP/raw-list-node"
  stopped "skift-prints [$printed]" "skift printed something that is not"
done
reset
alpha
echo '{}' >"$TMP/raw-list-node"
try --run --repo alpha
check "an-empty-list-is-nothing-to-do" "0" "$rc"
has "an-empty-list-says-so" "$TMP/out" "decision: nothing to take (0 repositories"

for call in "node list" "project list" "node show"; do
  reset
  alpha
  echo "$call" >"$TMP/skift-fails"
  stopped "skift-fails [$call]" 'skift failed (rc=1): {"code":"unavailable"}'
done

# SKIFT_PROJECT is a filter on every list, so the tick does not pass it on.
reset
alpha
SKIFT_PROJECT=beta try
has "skift-project-does-not-narrow-the-reads" "$TMP/out" "decision: take alpha#3"

reset
alpha
node 9 technicalpickles/alpha true | jq -sc . >"$TMP/page3.json"
node 4 technicalpickles/gamma true | jq -sc . >"$TMP/page2.json"
try
has "every-page-is-read" "$TMP/out" "decision: take alpha#9 in technicalpickles/alpha"

# --- tiers ----------------------------------------------------------------------------------------
reset
mkdir -p "$R/local"
cat >"$R/local/tiers.toml" <<'TOML'
[[repo]]
name = "technicalpickles/zeta"
tiers = ["dormant", "maintained"]
signal = "x"
note = "y"
fair_game = ["mill"]
untrusted_input = ["mill"]
TOML
node 4 technicalpickles/zeta true | nodes
try
has "local-tiers-are-read" "$TMP/out" "decision: take zeta#4 in technicalpickles/zeta"
sed 's/zeta/alpha/' "$R/local/tiers.toml" >"$TMP/edited"
cp "$TMP/edited" "$R/local/tiers.toml"
stopped "declared-in-both-files" "technicalpickles/alpha is declared twice"

# What src/tiers.rs refuses about the keys the tick reads, this refuses.
bad_tiers() { # bad_tiers WHY TOML
  reset
  alpha
  printf '%b' "$2" >"$R/tiers.toml"
  stopped "bad-tiers [${2//$'\n'/\\n}]" "$1"
}
entry='[[repo]]\nname = "technicalpickles/alpha"\ntiers = ["active"]\n'
for bad in 'fair_game = ["Mill"]' 'fair_game = "mill"' 'fair_game = [1]' 'untrusted_input = ["other"]' 'tiers = ["gone"]' 'tiers = "active"' 'tiers = [["active"]]'; do
  case $bad in tiers*) bad_tiers "must be a list drawn from" "[[repo]]\nname = \"technicalpickles/alpha\"\n$bad\n" ;; *) bad_tiers "must be a list drawn from" "$entry$bad\n" ;; esac
done
bad_tiers "declares no tiers" '[[repo]]\nname = "technicalpickles/alpha"\ntiers = []\n'
bad_tiers "declares no tiers" '[[repo]]\nname = "technicalpickles/alpha"\n'
bad_tiers "untrusted_input needs fair_game" "${entry}untrusted_input = [\"mill\"]\n"
bad_tiers "unknown keys ['fair_gme']" "${entry}fair_gme = [\"mill\"]\n"
bad_tiers "is declared twice" "$entry${entry//technicalpickles/TechnicalPickles}"
bad_tiers "something other than [[repo]] tables" "top = 1\n$entry"
bad_tiers "something other than [[repo]] tables" '[repo]\nname = "technicalpickles/alpha"\ntiers = ["active"]\n'
bad_tiers "something other than [[repo]] tables" 'repo = [1]\n'
bad_tiers "tiers.toml" '[[repo]\n'
for name in alpha technicalpickles/Alpha technicalpickles/ technicalpickles/.. technicalpickles/a..b 'technicalpickles/alpha\\n' \
  'technicalpickles/a b' technicalpickles/a/b "technicalpickles/$(printf 'a%.0s' $(seq 196))"; do
  bad_tiers "is not owner/repo" "[[repo]]\nname = \"$name\"\ntiers = [\"active\"]\n"
done
bad_tiers "is not owner/repo" '[[repo]]\nname = 3\ntiers = ["active"]\n'
reset
rm "$R/tiers.toml"
stopped "missing-tiers" "tiers.toml"

# --- the decision ---------------------------------------------------------------------------------
command_for() { # command_for N: the mill command for alpha#N
  echo "run alpha#$1 --project alpha --workflow dependency-alerts --workflow-dir $R/mill/workflows/dependency-alerts" \
    "--origin https://github.com/technicalpickles/alpha.git --skift-address $ADDRESS --env-mode strict --no-ask"
}
reset
{ node 1 technicalpickles/alpha true untrusted-input; node 5 technicalpickles/beta true; node 7 technicalpickles/alpha true untrusted-input; } | nodes
try
check "dry-run-exits-clean" "0" "$rc"
has "dry-run-takes-newest-of-the-opted-in-repo" "$TMP/out" "decision: take alpha#7 in technicalpickles/alpha"
has "dry-run-notes-superseded" "$TMP/out" "1 older finding(s) superseded"
has "dry-run-prints-the-command" "$TMP/out" "would run: mill $(command_for 7)"
has "untrusted-opt-in-gates-per-repo" "$TMP/out" "refused  technicalpickles/beta beta#5: untrusted input"
check "dry-run-starts-no-mill" "no no" "$(there "$TMP/worker-argv") $(there "$TMP/dry-run-argv")"
check "dry-run-takes-no-lock" "no" "$(there "$ALMANAC_MILL_LOG_DIR/lock")"
check "dry-run-is-logged" "tick dry-run take alpha#7" "$(ticks '.[] | "\(.event) \(.mode) \(.decision) \(.node)"')"
check "dry-run-only-lists" "0" "$(grep -vcE '^(node|project) list ' "$TMP/skift-calls" || true)"

reset
cat >>"$R/tiers.toml" <<'TOML'
[[repo]]
name = "technicalpickles/zeta"
tiers = ["active"]
fair_game = ["mill"]
untrusted_input = ["mill"]
TOML
{ node 3 technicalpickles/alpha true; node 8 technicalpickles/zeta true; } | nodes
try
has "newest-finding-wins-between-repos" "$TMP/out" "decision: take zeta#8 in technicalpickles/zeta (1 other eligible, next tick)"
# With --repo every other repository is refused, however new its finding, because the token
# reaches that one only.
try --repo alpha
has "repo-takes-its-own-finding" "$TMP/out" "decision: take alpha#3 in technicalpickles/alpha"
has "repo-refuses-a-finding-for-another-repository" "$TMP/out" \
  "refused  technicalpickles/zeta zeta#8: this tick is for technicalpickles/alpha only, the one repository its token reaches"
try --run --repo zeta
check "run-for-one-repository-takes-it" "0 zeta#8" "$rc $(sed -n 2p "$TMP/worker-argv")"
reset
cat >>"$R/tiers.toml" <<'TOML'
[[repo]]
name = "technicalpickles/zeta"
tiers = ["active"]
fair_game = ["mill"]
untrusted_input = ["mill"]
TOML
node 8 technicalpickles/zeta true | nodes
try --run --repo alpha
check "a-finding-for-another-repository-is-not-run" "0 no 0" "$rc $(there "$TMP/worker-argv") $(runs)"
has "a-finding-for-another-repository-is-refused" "$TMP/out" "zeta#8: this tick is for technicalpickles/alpha only"

# --- ordinary nodes ---------------------------------------------------------------------------------
# work N SLUG PRIORITY [LABEL...]: an ordinary node a person labelled mill-ready.
work() {
  local n=$1 slug=$2 priority=$3 labels
  shift 3
  labels=$(printf '%s\n' mill-ready "$@" | jq -R . | jq -sc .)
  jq -nc --arg id "$(printf '01M9%022d' "$n")" --arg ref "$slug#$n" --arg p "$priority" --argjson labels "$labels" \
    '{id: $id, title: "Say which file is missing", kind: "task", status: "open", priority: $p, labels: $labels, reference: $ref, ready: true}'
}
marked() { jq -sc . >"$TMP/marked.json"; }
others() { jq -sc . >"$TMP/others.json"; }
over() { # over NAME REASON: a dry run passes over alpha#3, or $node_ref in $node_repo, for the reason
  refused "$1" "passed over ${node_ref:-alpha#3} (${node_repo:-technicalpickles/alpha}): $2"
  has "$1-nothing-to-take" "$TMP/out" "(1 nodes labelled mill-ready, none eligible)"
}
# alpha declares untrusted_input too, and an ordinary node needs only fair_game.
fair() {
  reset
  sed '/^untrusted_input/d' "$R/tiers.toml" >"$TMP/edited"
  cp "$TMP/edited" "$R/tiers.toml"
}
ordinary_for() { command_for "$1" | sed 's/dependency-alerts/gated-quick-fix/g'; }

fair
work 3 alpha p2 | marked
try
check "ordinary-exits-clean" "0" "$rc"
has "ordinary-is-taken" "$TMP/out" "decision: take alpha#3 in technicalpickles/alpha: labelled mill-ready, no finding is eligible"
has "ordinary-prints-the-command" "$TMP/out" "would run: mill $(ordinary_for 3)"
check "ordinary-is-logged" "take alpha#3 gated-quick-fix true" "$(ticks '.[-1] | "\(.decision) \(.node) \(.workflow) \(.marked[0].ok)"')"
check "ordinary-dry-run-only-lists" "0 no" "$(grep -vcE '^(node|project) list ' "$TMP/skift-calls" || true) $(there "$TMP/worker-argv")"
try --run --repo alpha
check "ordinary-runs" "0 done" "$rc $(ticks '.[-1].outcome')"
check "ordinary-gets-the-printed-command" "$(ordinary_for 3)" "$(paste -sd' ' "$TMP/worker-argv")"

# A project may have another name than its repository, and mill gets the project's.
fair
work 3 alpha.web p2 | marked
try
has "ordinary-in-a-project-of-another-name" "$TMP/out" "run alpha.web#3 --project alpha.web --workflow gated-quick-fix"

# Findings first, as before, with no look at the other lane.
reset
alpha
work 9 alpha p0 | marked
try
has "a-finding-goes-first" "$TMP/out" "decision: take alpha#3 in technicalpickles/alpha"
has "a-finding-goes-first-and-says-so" "$TMP/out" "nodes labelled mill-ready: not looked at, because a finding goes first"
lacks "a-finding-needs-no-look-at-marked-nodes" "$TMP/skift-calls" "mill-ready"
# An ordinary node's gate does not hold a finding back.
work 9 alpha p0 mill-gate | others
try
has "an-ordinary-gate-leaves-findings-alone" "$TMP/out" "decision: take alpha#3"

fair
{ work 3 alpha p2; work 5 alpha p1; work 4 alpha p1; work 2 beta p3; } | marked
try
has "priority-then-oldest" "$TMP/out" "decision: take alpha#4"
has "the-others-say-who-is-ahead" "$TMP/out" "eligible alpha#5 (technicalpickles/alpha): eligible, p1, behind alpha#4"

# The label is the only way in. skift filters by it, and the tick checks what came back.
fair
work 3 alpha p2 | as '.labels = ["followup"]' | marked
stopped "ordinary-without-the-label" "skift returned a malformed mill-ready node"
for broken in '.status = "done"' 'del(.id)' '.reference = "alpha#1; touch PWNED"' 'del(.priority)' '.priority = "urgent"' \
  '.labels = "mill-ready"' '.title = 7'; do
  fair
  work 3 alpha p2 | as "$broken" | marked
  stopped "malformed-ordinary [$broken]" "skift returned a malformed mill-ready node"
done

# Only a repository that is opted in, with a project that delivers to it.
fair
work 3 gamma p0 | marked
node_ref=gamma#3 node_repo=technicalpickles/gamma over "ordinary-in-an-undeclared-repository" "not declared fair game for mill"
work 3 delta p0 | marked
node_ref=delta#3 node_repo=otherowner/delta over "ordinary-of-another-owner" "the GitHub App is installed for technicalpickles only"
work 3 notes p0 | marked
node_ref=notes#3 node_repo="no repository" over "ordinary-with-no-repository" "its skift project does not deliver to a GitHub repository"
work 3 beta p0 | marked
try --run --repo alpha
has "ordinary-for-another-repository" "$TMP/out" "beta#3 (technicalpickles/beta): this tick is for technicalpickles/alpha only"
check "ordinary-for-another-repository-is-not-run" "0 no" "$rc $(there "$TMP/worker-argv")"

# What the node itself says.
state() { # state NAME JQ REASON
  fair
  work 3 alpha p2 | as "$2" | marked
  over "$1" "$3"
}
state "ordinary-held" '.held = true' "it is held"
state "ordinary-claimed" '.claimed = true' "a worker has it"
state "ordinary-blocked" '.blocked = true' "it is blocked, by other work or by a gate"
state "ordinary-not-ready" 'del(.ready)' "it is not ready"
state "ordinary-mine" '.labels += ["mine"]' "it is labelled mine"
state "ordinary-for-a-person" '.assignee_kind = "user"' "only a person can complete it"
state "finding-marked-as-ordinary" '.title = "security-alerts: 2 overdue on technicalpickles/alpha (2 high)"' "it is a security finding"
# Even where untrusted_input is declared.
reset
work 3 alpha p2 untrusted-input | marked
over "ordinary-untrusted" "it is labelled untrusted-input"

# One open pull request per repository.
fair
work 3 alpha p2 | marked
echo '[{"reference": "alpha.web#2", "status": "open", "claimed": true}]' >"$TMP/others.json"
over "ordinary-beside-a-worker" "a worker has alpha.web#2, in the same repository"
echo '[{"reference": "alpha#8", "status": "open", "labels": ["mill-gate", "mill-run-x"]}]' >"$TMP/others.json"
over "ordinary-beside-an-open-gate" "mill's gate alpha#8 waits for a person, in the same repository"

ran() { # ran TICK NODE [OUTCOME]: the log lines of an earlier run
  mkdir -p "$ALMANAC_MILL_LOG_DIR"
  chmod 700 "$ALMANAC_MILL_LOG_DIR"
  {
    jq -nc --arg t "$1" --arg n "$2" '{tick: $t, event: "start", node: $n}'
    [ -z "${3:-}" ] || jq -nc --arg t "$1" --arg n "$2" --arg o "$3" '{tick: $t, event: "outcome", node: $n, outcome: $o}'
  } >>"$ALMANAC_MILL_LOG_DIR/ticks.jsonl"
}
# A run whose gate was answered goes on before another node starts, whatever the priorities.
fair
{ work 3 alpha p0; work 7 alpha p3; } | tee "$TMP/edited" | marked
others <"$TMP/edited"
ran a alpha#7 waiting
try
has "an-unfinished-run-goes-on-first" "$TMP/out" "decision: take alpha#7"
has "an-unfinished-run-holds-the-rest-back" "$TMP/out" "passed over alpha#3 (technicalpickles/alpha): the run of alpha#7 is not finished"
# With the label gone from the unfinished one, nothing starts beside it.
work 3 alpha p0 | marked
over "an-unmarked-unfinished-run-holds-the-rest-back" "the run of alpha#7 is not finished"
work 3 alpha p0 | others
try
has "a-finished-run-holds-nothing-back" "$TMP/out" "decision: take alpha#3"

fair
work 3 alpha p2 | marked
for t in a b c; do ran $t alpha#3 failed; done
over "ordinary-with-three-bad-runs" "3 of its runs did not end well"

# skift may send no labels at all as null.
fair
work 3 alpha p2 | marked
work 4 alpha p2 | as '.labels = null' | others
try
has "a-neighbour-with-null-labels" "$TMP/out" "decision: take alpha#3"

# The label can go between the decision and the run.
fair
work 3 alpha p2 | marked
work 3 alpha p2 | as '.labels = []' >"$TMP/seen.json"
stopped "ordinary-unmarked-by-now" "alpha#3 is no longer labelled mill-ready"
# So can a label that rules it out arrive.
for l in untrusted-input mine; do
  fair
  work 3 alpha p2 | marked
  work 3 alpha p2 | as ".labels += [\"$l\"]" >"$TMP/seen.json"
  stopped "ordinary-$l-by-now" "alpha#3 is now labelled $l"
done
fair
work 3 alpha p2 | marked
rm -r "$R/mill/workflows/gated-quick-fix"
stopped "ordinary-without-its-workflow" "$R/mill/workflows/gated-quick-fix has no workflow.yaml"

# --- before mill starts ---------------------------------------------------------------------------
flow=$R/mill/workflows/dependency-alerts
unfit() { # unfit NAME REASON: --run stops, and leaves no run against the node
  stopped "$1" "$2"
  check "$1-is-logged" "take|not started" "$(ticks '"\(.[0].decision)|\(.[1].outcome)"')"
}
# The token is root's to deliver, and no run starts without one mill could use.
reset
alpha
unset CREDENTIALS_DIRECTORY
unfit "no-token-delivered" "no token was delivered: \$CREDENTIALS_DIRECTORY is not set"
export CREDENTIALS_DIRECTORY=$TMP/creds
CREDENTIALS_DIRECTORY="" unfit "no-token-delivered [empty]" "no token was delivered"
CREDENTIALS_DIRECTORY=creds unfit "no-token-delivered [relative]" "no token was delivered"
rm "$TMP/creds/forge-token"
unfit "no-token-in-the-directory" "no token in $TMP/creds: No such file or directory"
rm -r "$TMP/creds"
unfit "no-credentials-directory" "no token in $TMP/creds: No such file or directory"
for said in "" "\n" "  \n\t\n"; do
  reset
  alpha
  printf '%b' "$said" >"$TMP/creds/forge-token"
  unfit "empty-token [$said]" "the token in $TMP/creds is empty"
done
reset
alpha
chmod 000 "$TMP/creds/forge-token"
unfit "unreadable-token" "no token in $TMP/creds: Permission denied"
chmod 600 "$TMP/creds/forge-token"
reset
alpha
rm -r "$R/mill/workflows"
unfit "no-workflow-directory" "$flow has no workflow.yaml"
try
has "dry-run-says-a-run-would-stop" "$TMP/out" "a run would stop here: $flow has no workflow.yaml"
reset
alpha
rm "$flow/scripts/clean-tree"
unfit "no-step-script" "$flow/scripts/clean-tree is missing or not executable"
reset
alpha
touch "$TMP/mill-dry-run-fails"
unfit "mill-would-refuse" "mill would not run it: mill: workflow dependency-alerts is not pushed"
for sidecar in "" relative.js "$TMP/nope.js"; do
  reset
  alpha
  MILL_SIDECAR=$sidecar unfit "no-sidecar [$sidecar]" "MILL_SIDECAR is not the absolute path"
done
reset
alpha
node 3 technicalpickles/alpha false >"$TMP/seen.json"
unfit "node-no-longer-ready" "alpha#3 is no longer the ready node this tick judged"
node 4 technicalpickles/alpha true | as '.reference = "alpha#3"' >"$TMP/seen.json"
unfit "another-node-by-now" "is no longer the ready node this tick judged"
echo '{}' >"$TMP/raw-show-node"
unfit "no-node-by-now" "skift printed something that is not a node"
reset
alpha
mkdir -p "$TMP/bin-no-mill"
ln -sf "$TMP/bin/skift" "$TMP/bin-no-mill/skift"
PATH="$TMP/bin-no-mill:${PATH#"$TMP/bin:"}" unfit "no-mill-on-path" "mill is not on PATH"
check "failed-preflights-do-not-count-as-runs" "0" "$(ticks 'map(select(.event == "start")) | length')"

# --- --run ----------------------------------------------------------------------------------------
reset
alpha
try --run --repo alpha </dev/zero
check "run-exits-0" "0" "$rc"
check "mill-gets-the-printed-command" "$(command_for 3)" "$(paste -sd' ' "$TMP/worker-argv")"
check "mill-was-asked-first" "$(command_for 3) --dry-run" "$(paste -sd' ' "$TMP/dry-run-argv")"
lacks "mills-dry-run-gets-no-token" "$TMP/dry-run-env" "CREDENTIALS_DIRECTORY"
check "mill-reads-the-delivered-token" "$TMP/creds/forge-token $TOKEN" "$(cat "$TMP/worker-file") $(cat "$TMP/worker-token")"
check "the-tick-leaves-roots-token-alone" "$TOKEN" "$(cat "$TMP/creds/forge-token")"
check "mill-has-no-stdin" "null" "$(cat "$TMP/worker-stdin")"
for f in worker-argv worker-env out err log/ticks.jsonl; do lacks "token-not-in-$f" "$TMP/$f" "$TOKEN"; done
check "run-is-logged" "tick start outcome" "$(ticks 'map(.event) | join(" ")')"
check "run-log-lines-share-an-id" "1" "$(ticks 'map(.tick) | unique | length')"
check "run-logs-the-outcome" "alpha#3 technicalpickles/alpha done 0 the node is done" \
  "$(ticks '.[-1] | "\(.node) \(.repo) \(.outcome) \(.mill_rc) \(.detail)"')"

# mill gets a named list of variables and nothing else.
reset
alpha
GH_TOKEN=secret1 GITHUB_TOKEN=secret2 OP_SERVICE_ACCOUNT_TOKEN=secret3 SOME_NEW_TOKEN=secret4 MILL_FORGE_TOKEN=secret5 \
  SKIFT_PROJECT=beta SKIFT_SOCKET=/nope SKIFT_CONFIG=/nope MILL_CONFIG=/some/mill.toml try --run --repo alpha
check "run-with-an-ambient-skift-socket-and-config" "0" "$rc"
check "mill-environment-is-an-allowlist" "CREDENTIALS_DIRECTORY MILL_CONFIG MILL_SIDECAR" \
  "$(cut -d= -f1 "$TMP/worker-env" | grep -vxE 'HOME|LANG|LC_ALL|LC_CTYPE|LOGNAME|PATH|SHELL|TERM|TMPDIR|TZ|USER|XDG_RUNTIME_DIR|XDG_CONFIG_HOME|XDG_STATE_HOME|DBUS_SESSION_BUS_ADDRESS|MILL_SOCKET|PWD|SHLVL|_|__CF.*' | sort | paste -sd' ' -)"
lacks "ambient-credentials-stay-out" "$TMP/worker-env" "secret"
has "mill-keeps-path" "$TMP/worker-env" "PATH=$PATH"
# Under its unit the tick's HOME is root's, so nothing in the account's home runs in it. mill gets
# the account's own.
reset
alpha
HOME=/ try --run --repo alpha
has "mill-gets-the-accounts-home" "$TMP/worker-env" "HOME=$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')"

# mill exits 0 when it finishes, when it waits at the workflow's gate, and when it parks a run whose
# step ran out of retries. The node says whether it finished, and mill's ledger which gate it is.
outcome() { # outcome NAME AFTER STATUS WANT [LOGS_RC]
  reset
  alpha
  echo "$2" >"$TMP/after.json"
  echo "${5:-1}" >"$TMP/mill-logs-rc"
  try --run --repo alpha
  check "$1-exit-status" "$3" "$rc"
  check "$1-outcome" "$4" "$(ticks '.[-1].outcome')"
}
outcome "dropped-node" '{"status": "dropped"}' 0 "done"
outcome "gated-node" '{"status": "open", "blocked": true}' 0 waiting 3
outcome "parked-node" '{"status": "open", "blocked": true}' 1 parked 4
has "parked-node-says-so" "$TMP/err" "mill run: parked: a step ran out of retries"
outcome "blocked-node-of-a-failed-run" '{"status": "open", "blocked": true}' 1 unfinished 1
outcome "blocked-node-of-a-finished-run" '{"status": "open", "blocked": true}' 1 unfinished 0
outcome "node-left-ready" '{"status": "open", "ready": true}' 1 unfinished
outcome "node-left-leased" '{"status": "open", "claimed": true}' 1 unfinished
reset
alpha
does <<<'sys.exit(3)'
try --run --repo alpha
check "mill-failure-fails-the-tick" "1" "$rc"
check "mill-failure-is-logged" "failed mill exited 3" "$(ticks '.[-1] | "\(.outcome) \(.detail)"')"
reset
alpha
does <<<'(TMP / "skift-fails").write_text("node show")'
try --run --repo alpha
check "unreadable-result-fails-the-tick" "1" "$rc"
check "unreadable-result-is-logged" "failed skift failed" "$(ticks '.[-1] | "\(.outcome) \(.detail[:12])"')"

# The token taken away in the middle of a run stops it. Under systemd the token unit's end stops the
# tick first; this is the tick's own look, for every other way it goes. A renewal is one rename, so
# the file is never missing and the run goes on.
for change in 'token.unlink()' 'token.write_text("")' 'token.write_text("\n")' 'creds.rename(creds.with_name("creds-gone"))'; do
  reset
  alpha
  limits WATCH_SECONDS=0.2
  does <<PY
step("import time; time.sleep(60)")
time.sleep(1)
$change
(TMP / "worker-took-it").touch()
time.sleep(60)
PY
  try --run --repo alpha
  check "token-taken-away [$change]" "1 yes 0" "$rc $(there "$TMP/worker-took-it") $(running)"
  check "token-taken-away-is-logged [$change]" "killed stopped because the token went away" \
    "$(ticks '.[-1] | "\(.outcome) \(.detail | split(":")[0])"')"
  rm -rf "$TMP/creds-gone"
done
reset
alpha
limits WATCH_SECONDS=0.2
does <<'PY'
for n in range(10):
    (creds / "forge-token.new").write_text(f"ghs_renewed{n}\n")
    os.rename(creds / "forge-token.new", token)
    time.sleep(0.2)
PY
try --run --repo alpha
check "a-renewed-token-keeps-the-run" "0 done ghs_renewed9" "$rc $(ticks '.[-1].outcome') $(cat "$TMP/creds/forge-token")"

# --- giving up on a node --------------------------------------------------------------------------
reset
alpha
ran a alpha#3 killed
ran b alpha#3 parked
try
has "two-bad-runs-are-retried" "$TMP/out" "decision: take alpha#3"
ran c alpha#3 # killed outright: no outcome
refused "three-bad-runs-are-enough" "alpha#3: 3 of its runs did not end well, so a person looks first"
{ node 3 technicalpickles/alpha true; node 4 technicalpickles/alpha true; } | nodes
try
has "a-newer-finding-starts-over" "$TMP/out" "decision: take alpha#4"
reset
alpha
for t in a b c; do ran $t alpha#3 waiting; ran $t$t alpha#3 "done"; ran $t$t$t beta#1 failed; done
try
has "good-runs-and-other-nodes-do-not-count" "$TMP/out" "decision: take alpha#3"
reset
alpha
does <<<'sys.exit(1)'
for _ in 1 2 3; do rm -f "$TMP/worker-argv"; try --run --repo alpha; done
rm -f "$TMP/worker-argv"
check "three-failures-were-runs" "3" "$(runs)"
try --run --repo alpha
check "a-fourth-run-never-starts" "0 3 no" "$rc $(runs) $(there "$TMP/worker-argv")"
for line in 'not json' '[]' '{"event": "start"}'; do
  reset
  alpha
  ran a alpha#3 "done"
  echo "$line" >>"$ALMANAC_MILL_LOG_DIR/ticks.jsonl"
  stopped "unreadable-log [$line]" "ticks.jsonl line 3 can't be read, so earlier runs can't be counted"
done
# The docs' remedy for a line cut short: delete the line the error names.
reset
alpha
ran a alpha#3 "done"
printf '{"tick": "b", "ev' >>"$ALMANAC_MILL_LOG_DIR/ticks.jsonl"
stopped "torn-log-line" "ticks.jsonl line 3 can't be read"
stopped "torn-log-line-again" "ticks.jsonl line 3 can't be read"
sed 3d "$ALMANAC_MILL_LOG_DIR/ticks.jsonl" >"$TMP/edited"
cp "$TMP/edited" "$ALMANAC_MILL_LOG_DIR/ticks.jsonl"
try
has "deleting-the-torn-line-is-enough" "$TMP/out" "decision: take alpha#3"

# --- time -----------------------------------------------------------------------------------------
check "limits-are-the-documented-ones" "6h 3 100s" "$(python3 - "$here/mill-tick" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
limit = lambda name: eval(re.search(rf"^{name} = ([0-9 *]+)$", text, re.M).group(1))
print(f"{limit('RUN_SECONDS') // 3600}h {limit('MAX_BAD_RUNS')} {limit('MILL_GRACE_SECONDS')}s")
PY
)"
for row in "| One run | 6 hours |" "| Bad runs of one node | three |" \
  "waits up to 100 seconds for it"; do
  has "docs-say [$row]" "$repo_root/docs/mill-tick.md" "$row"
done
for name in dependency-alerts gated-quick-fix; do
  committed=$repo_root/mill/workflows/$name
  reset
  if [ "$name" = dependency-alerts ]; then alpha; else work 3 alpha p2 | marked; fi
  rm -r "$R/mill/workflows/$name"
  cp -R "$committed" "$R/mill/workflows/$name"
  try --run --repo alpha
  check "the-committed-workflow-runs [$name]" "0 $name" "$rc $(sed -n 6p "$TMP/worker-argv")"
  # The steps before the gate at their own timeouts. A run needs room for that and some retries.
  check "the-committed-workflow-fits-in-a-run [$name]" "yes" "$(awk '
    /^  - name:/ { if (n && !gate) sum += t; n++; gate = t = 0 }
    /^    kind: gate/ { gate = 1 }
    /^    timeout: [0-9]+[hm]$/ { t = $2 * ($2 ~ /h$/ ? 60 : 1) }
    /^    timeout:/ && !t { bad = 1 }
    END { if (!gate) sum += t; print (n > 1 && !bad && sum > 0 && sum <= 330 ? "yes" : "no: " sum " minutes") }
  ' "$committed/workflow.yaml")"
done

reset
alpha
limits RUN_SECONDS=2 WATCH_SECONDS=0.2
does <<'PY'
step("import time; time.sleep(60)")
time.sleep(60)
PY
try --run --repo alpha
check "run-over-the-limit-is-stopped" "1 0" "$rc $(running)"
check "run-over-the-limit-is-logged" "killed stopped at the limit of 0 minutes" "$(ticks '.[-1] | "\(.outcome) \(.detail)"')"

# --- stopping -------------------------------------------------------------------------------------
start() { # start: a tick in the background, until mill says its steps are up
  # A background job of a script ignores SIGINT, and the tick must not inherit that.
  python3 -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' \
    "$tick" --run --repo alpha >"$TMP/out" 2>"$TMP/err" &
  pid=$!
  disown -h 2>/dev/null || true
  await "$1"
}
finish() { rc=0; wait "$pid" || rc=$?; }

# mill ends on SIGTERM and leaves its steps: one that stops when told, one that has to be killed,
# and one whose parent is gone.
for sig in TERM INT HUP; do
  reset
  alpha
  limits WATCH_SECONDS=0.2 LEFTOVER_GRACE_SECONDS=2
  does <<'PY'
step("import time; time.sleep(60)")
step(IGNORE + "time.sleep(60)")
step(f"""import subprocess, sys, time
child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], start_new_session=True)
open({str(TMP / 'pids')!r}, 'a').write(f'{{child.pid}}\\n')
time.sleep(1.5)""")
time.sleep(3)
(TMP / "worker-up").touch()
time.sleep(60)
PY
  start "$TMP/worker-up"
  check "steps-are-running-before-sig$sig" "4" "$(running)"
  kill -"$sig" "$pid"
  finish
  check "sig$sig-ends-the-tick" "$((128 + $(kill -l "$sig")))" "$rc"
  check "sig$sig-leaves-nothing-running" "0" "$(running)"
  check "sig$sig-leaves-roots-token-alone" "$TOKEN" "$(cat "$TMP/creds/forge-token")"
  check "sig$sig-is-logged" "killed stopped by SIG$sig" "$(ticks '.[-1] | "\(.outcome) \(.detail)"')"
done

# More signals while it cleans up do not cut the cleanup short.
reset
alpha
limits MILL_GRACE_SECONDS=2 LEFTOVER_GRACE_SECONDS=2
does <<'PY'
signal.signal(signal.SIGTERM, signal.SIG_IGN)
step(IGNORE + "time.sleep(60)")
time.sleep(1)
(TMP / "worker-up").touch()
time.sleep(60)
PY
start "$TMP/worker-up"
kill -TERM "$pid"
sleep 0.5
kill -TERM "$pid"
sleep 0.5
kill -TERM "$pid"
sleep 2
kill -INT "$pid"
finish
check "more-signals-keep-the-first-status" "143" "$rc"
check "more-signals-still-stop-everything" "0" "$(running)"
check "more-signals-still-log-the-outcome" "killed stopped by SIGTERM" "$(ticks '.[-1] | "\(.outcome) \(.detail)"')"

# On Linux the tick adopts a process whose parent ends between two looks. On macOS it gets away.
if [ "$(uname)" = Linux ]; then
  reset
  alpha
  limits WATCH_SECONDS=1
  does <<'PY'
step(f"""import subprocess, sys, time
time.sleep(4)
child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])
open({str(TMP / 'pids')!r}, 'a').write(f'{{child.pid}}\\n')""").wait()
(TMP / "worker-up").touch()
time.sleep(60)
PY
  start "$TMP/worker-up"
  check "orphan-is-running-before-the-signal" "2" "$(running)"
  kill -TERM "$pid"
  finish
  check "orphan-between-looks-is-stopped" "143 0" "$rc $(running)"
fi

# mill gets time to stop its own run.
reset
alpha
does <<'PY'
def stop(*_):
    time.sleep(1)
    (TMP / "worker-released").touch()
    sys.exit(0)
signal.signal(signal.SIGTERM, stop)
(TMP / "worker-up").touch()
time.sleep(60)
PY
start "$TMP/worker-up"
kill -TERM "$pid"
finish
check "mill-may-stop-by-itself" "143 yes" "$rc $(there "$TMP/worker-released")"

# A signal before mill starts means it never does.
reset
alpha
touch "$TMP/mill-dry-run-hangs"
start "$TMP/dry-running"
kill -TERM "$pid"
finish
check "signal-before-mill-ends-the-tick" "143" "$rc"
check "signal-before-mill-starts-nothing" "no 0" "$(there "$TMP/worker-argv") $(runs)"
check "signal-before-mill-is-logged" "not started stopped by SIGTERM" "$(ticks '.[-1] | "\(.outcome) \(.detail)"')"

# A run that ends by itself leaves nothing running either.
reset
alpha
limits WATCH_SECONDS=0.2
does <<'PY'
step("import time; time.sleep(60)")
time.sleep(1.5)
PY
try --run --repo alpha
check "leftovers-of-a-finished-run-are-stopped" "0 0" "$rc $(running)"

# With SIGKILL taken out of the tick, a step that ignores SIGTERM stands in for one nothing can stop.
reset
alpha
limits WATCH_SECONDS=0.2 LEFTOVER_GRACE_SECONDS=1
sed 's/in (signal.SIGTERM, signal.SIGKILL):/in (signal.SIGTERM,):/' "$tick" >"$TMP/edited"
cat "$TMP/edited" >"$tick"
does <<'PY'
step(IGNORE + "time.sleep(60)")
time.sleep(1.5)
PY
try --run --repo alpha
check "a-process-left-running-fails-a-good-run" "1 1 done" "$rc $(running) $(ticks '.[-1].outcome')"
check "a-process-left-running-is-logged" "$(tail -1 "$TMP/pids")" "$(ticks '.[-1].left_running | join(" ")')"

# A mill that needs longer than the old 60 second wait to stop, with a fake clock so it takes no
# time: it stops 90 seconds after SIGTERM, as a `mill run` does that spends its 30 second grace
# and then its minute of clean-up. The tick must wait for it, not signal it again. Another that
# never stops must be dealt with inside the two minutes the docs advise for TimeoutStopSec.
while IFS= read -r line; do
  case $line in ok*) pass "${line#ok }" ;; *) fail "slow-stop" "$line" ;; esac
done < <(python3 - "$here/mill-tick" 2>&1 <<'PY'
import importlib.machinery, importlib.util, sys, types
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("mill_tick", sys.argv[1])
tick = importlib.util.module_from_spec(importlib.util.spec_from_loader("mill_tick", loader))
loader.exec_module(tick)

now = [0.0]
tick.time = types.SimpleNamespace(monotonic=lambda: now[0], sleep=lambda s: now.__setitem__(0, now[0] + s))
signals = []
tick.os.kill = lambda pid, sig: signals.append((pid, sig))
MILL = 999999
current = []
tick.processes = lambda: {tick.os.getpid(): (1, "s"), **({} if current[0].poll() is not None else {MILL: (tick.os.getpid(), "s")})}

class Mill:
    pid = MILL
    def __init__(self, stops_after):
        self.stops_after, self.asked, self.killed = stops_after, None, False
    def terminate(self):
        self.asked = now[0]
    def kill(self):
        self.killed = True
    def poll(self):
        return 0 if self.asked is not None and now[0] - self.asked >= self.stops_after else None

def say(name, good):
    print(("ok " if good else "wrong: ") + name)

mill = Mill(90)
current[:] = [mill]
left = tick.Family(mill).stop()
say("a-mill-that-needs-90s-to-stop-is-waited-for", mill.poll() == 0 and not mill.killed and signals == [] and left == [])

now[0], signals[:] = 0.0, []
mill = Mill(10 ** 6)
current[:] = [mill]
tick.Family(mill).stop()
say("a-mill-that-never-stops-is-killed", mill.killed)
say("stopping-fits-two-minutes", now[0] <= 120)
PY
)

# What can't be staged from outside: a reused pid, a process list that fails, and a chain of
# processes that all appear between two looks.
while IFS= read -r line; do
  case $line in ok*) pass "${line#ok }" ;; *) fail "processes" "$line" ;; esac
done < <(python3 - "$here/mill-tick" 2>&1 <<'PY'
import importlib.machinery, importlib.util, subprocess, sys
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("mill_tick", sys.argv[1])
tick = importlib.util.module_from_spec(importlib.util.spec_from_loader("mill_tick", loader))
loader.exec_module(tick)
tick.MILL_GRACE_SECONDS = tick.LEFTOVER_GRACE_SECONDS = 1
real = tick.processes

def sleeper():
    return subprocess.Popen(["sleep", "60"], start_new_session=True)

def say(name, good):
    print(("ok " if good else "wrong: ") + name)

def no_list():
    raise tick.Stop("can't list processes")

# The bystanders get another parent, or Linux would count them as orphans the tick adopted.
def table():
    return {pid: ((1, *rest) if pid in bystanders else (parent, *rest)) for pid, (parent, *rest) in real().items()}

mill, other = sleeper(), sleeper()
bystanders = {other.pid}
tick.processes = table
family = tick.Family(mill)
family.alive[other.pid] = "another start time"
left = family.stop()
say("a-reused-pid-is-not-signalled", other.poll() is None and left == [])
say("mill-itself-is-stopped", mill.poll() is not None)

mill = sleeper()
family = tick.Family(mill)
family.look()
family.alive[other.pid] = real()[other.pid][-1]
tick.processes = no_list
left = family.stop()
say("nothing-unconfirmed-is-signalled", other.poll() is None)
say("mill-is-stopped-without-a-list", mill.wait(5) is not None)
say("what-could-not-be-confirmed-is-reported", other.pid in left)

mill = sleeper()
family = tick.Family(mill)
left = family.stop()
say("a-list-that-never-worked-is-reported", left == [mill.pid])
mill.wait(5)

mill = sleeper()
tick.processes = lambda: {904: (903, "s"), 903: (902, "s"), 902: (mill.pid, "s"), mill.pid: (1, "s"), 905: (1, "s")}
family = tick.Family(mill)
family.look()
say("one-look-finds-grandchildren", set(family.alive) == {mill.pid, 902, 903, 904})
for proc in (mill, other):
    proc.kill()
    proc.wait()
PY
)

# Killed outright, the tick can stop nothing and mill goes on. It doesn't hold the lock, so the next
# tick works and counts the run. The lease keeps it off the node.
reset
alpha
does <<'PY'
step("import time; time.sleep(60)")
(TMP / "worker-up").touch()
time.sleep(60)
PY
start "$TMP/worker-up"
kill -KILL "$pid"
finish
node 3 technicalpickles/alpha false | nodes
try --run --repo alpha
check "what-a-killed-tick-left-does-not-hold-the-lock" "0 2" "$rc $(running)"
has "its-node-is-leased" "$TMP/out" "alpha#3 is not ready: leased or blocked"
check "a-killed-tick-has-a-start-and-no-outcome" "1 0" "$(ticks '[map(select(.event == "start")), map(select(.event == "outcome"))] | map(length) | join(" ")')"

# --- the lock and the log -------------------------------------------------------------------------
# One tick at a time: the second says so, and a dry run needs no lock.
reset
alpha
does <<<'(TMP / "worker-up").touch(); time.sleep(3)'
start "$TMP/worker-up"
try --run --repo alpha
check "second-tick-exits-clean" "0" "$rc"
has "second-tick-says-so" "$TMP/out" "another tick holds the lock; nothing done"
check "locked-is-logged" "locked" "$(ticks '.[-1].decision')"
try
has "dry-run-needs-no-lock" "$TMP/out" "decision: take alpha#3"
finish
check "first-tick-is-undisturbed" "0 1" "$rc $(runs)"

reset
alpha
for mode in 755 750 710; do
  mkdir -p "$ALMANAC_MILL_LOG_DIR"
  chmod "$mode" "$ALMANAC_MILL_LOG_DIR"
  stopped "open-log-directory [$mode]" "must be a directory only you can use"
done
reset
alpha
mkdir -p "$TMP/elsewhere"
chmod 700 "$TMP/elsewhere"
ln -s "$TMP/elsewhere" "$ALMANAC_MILL_LOG_DIR"
stopped "symlinked-log-directory" "must be a directory only you can use"
reset
alpha
mkdir -p "$ALMANAC_MILL_LOG_DIR/ticks.jsonl"
chmod 700 "$ALMANAC_MILL_LOG_DIR"
stopped "unwritable-log" "could not write"
# The account can put anything in its log directory. A FIFO where the tick opens a file would hold it
# until systemd's limit, so the tick refuses one without waiting on it.
for f in ticks.jsonl lock skift.json.new; do
  reset
  alpha
  mkdir -m 700 "$ALMANAC_MILL_LOG_DIR"
  mkfifo "$ALMANAC_MILL_LOG_DIR/$f"
  rc=0
  perl -e 'alarm 30; exec @ARGV' "$tick" --run --repo alpha >"$TMP/out" 2>"$TMP/err" || rc=$?
  case $f in
    skift.json.new) check "fifo-$f-is-not-read" "0" "$rc" ;;
    *) check "fifo-$f-is-refused" "1 yes" "$rc $(grep -qF "$ALMANAC_MILL_LOG_DIR/$f" "$TMP/err" && echo yes)" ;;
  esac
done

# --- real mill ------------------------------------------------------------------------------------
skip_reason=""
real=${XDG_CACHE_HOME:-$HOME/.cache}/brined-almanac/mill-$MILL_COMMIT/mill
if [ ! -x "$real" ]; then
  if command -v go >/dev/null; then
    mkdir -p "$TMP/built" "$(dirname "$real")"
    if (cd "$TMP" && GOBIN=$TMP/built GOFLAGS='' go install "github.com/steading-ai/mill/cmd/mill@$MILL_COMMIT") >"$TMP/go-install" 2>&1; then
      mv "$TMP/built/mill" "$real"
    else
      skip_reason="building it failed: $(tail -1 "$TMP/go-install")"
    fi
  else
    skip_reason="there is no Go to build it with"
  fi
fi
if [ -z "$skip_reason" ]; then
  # A short HOME: mill refuses a workspace whose socket path would be too long.
  home=$(mktemp -d /tmp/mtick.XXXXXX)
  sockets=(--skift-socket /nonexistent/skift.sock --socket /nonexistent/mill.sock)
  real_mill() { env -i HOME="$home" PATH="$PATH" "$real" "$@" 2>&1 || true; }
  # Arguments are fine when real mill gets as far as asking skift for the node.
  for argv in "" "run" "walk alpha#3 --project alpha" "run alpha#3" "run alpha#3 --project=" "run alpha#3 --project" \
    "run alpha#3 beta#1 --project alpha" "run alpha#3 --project alpha --bogus" "run alpha#3 --project alpha --env-mode loose" \
    "run alpha#3 --project alpha" "run --project alpha alpha#3" "run alpha#3 --project=alpha --env-mode inherit --no-ask"; do
    read -ra words <<<"$argv"
    [[ $argv != run* || $argv == *"--project" ]] || words+=("${sockets[@]}")
    case $(real_mill ${words[@]+"${words[@]}"}) in *"get node alpha#3"*) want=accepted ;; *) want=refused ;; esac
    if env -u SKIFT_PROJECT MILL_STUB_PARSE_ONLY=1 "$TMP/bin/mill" ${words[@]+"${words[@]}"} 2>/dev/null; then got=accepted; else got=refused; fi
    check "stub-agrees-with-real-mill [$argv]" "$want" "$got"
    case $argv in "run alpha#3 --project alpha" | "run --project alpha alpha#3" | *inherit*) want=accepted ;; *) want=refused ;; esac
    check "real-mill-answers-as-expected [$argv]" "$want" "$got"
  done
  reset
  alpha
  try
  # Nothing listens on port 9 here, so real mill gets as far as dialing skift's address.
  read -ra words <<<"$(sed -n "s|^would run: mill ||; s|$ADDRESS|http://127.0.0.1:9|p" "$TMP/out")"
  real_mill "${words[@]}" >"$TMP/real-mill-out"
  has "real-mill-takes-the-ticks-command" "$TMP/real-mill-out" "get node alpha#3: unavailable: dial tcp 127.0.0.1:9"
  # The tick refuses the addresses real mill refuses, and takes the ones it takes.
  for address in http://127.0.0.1:9 http://127.0.0.1:9/ https://127.0.0.1:9 http://127.0.0.1:9/v1 http://u:p@127.0.0.1:9 \
    "http://127.0.0.1:9?x" ftp://127.0.0.1:9 unix:///run/skift/skift.sock; do
    case $(real_mill run alpha#3 --project alpha --skift-address "$address") in *"get node alpha#3"*) want=accepted ;; *) want=refused ;; esac
    case $(python3 -c 'import re, sys; print(bool(re.fullmatch(sys.argv[1], sys.argv[2])))' \
      "$(sed -n 's/^SKIFT_ADDRESS = re.compile(r"\(.*\)")$/\1/p' "$here/mill-tick")" "$address") in
      True) got=accepted ;; *) got=refused ;;
    esac
    check "tick-agrees-with-real-mill-on-the-address [$address]" "$want" "$got"
  done
  real_mill logs alpha#3 --follow --tail 1 --socket /nonexistent/mill.sock >"$TMP/real-mill-out"
  has "real-mill-takes-the-ticks-question" "$TMP/real-mill-out" "dial unix /nonexistent/mill.sock"
  real_mill "${words[@]}" --dry-run --socket /nonexistent/mill.sock >"$TMP/real-mill-out"
  has "real-mill-dry-run-needs-its-store" "$TMP/real-mill-out" "dial unix /nonexistent/mill.sock"
  rm -rf "$home"
fi

if [ -n "$skip_reason" ]; then
  {
    echo "****************************************************************************************"
    echo "SKIPPED: NOTHING HERE CHECKED THE TICK'S COMMAND AGAINST REAL MILL ($MILL_COMMIT)."
    echo "$skip_reason"
    echo "****************************************************************************************"
  } >&2
fi
if [ "$fails" -ne 0 ]; then echo "$fails failed"; exit 1; fi
