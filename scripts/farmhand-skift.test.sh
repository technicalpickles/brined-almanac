#!/usr/bin/env bash
set -euo pipefail

# Runs scripts/farmhand-run with FARMHAND_SOURCE=skift against a fake skift, with stub claude, gh,
# op, git and mise. The default source is scripts/farmhand-run.test.sh's job. The fake keeps its
# nodes in skift.json and answers the way skift 0.5.3 did on 2026-12-15: a claim takes only
# filters and answers {} when nothing matches, a dead lease is failed_precondition, a repeated
# request id writes nothing new, a comment has no time of its own, a commented node is ready again as
# soon as its lease is released, and a released lease shows nowhere on the node.
#
# Each case gets a fresh directory, $C, so nothing is cleared between cases.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$here/.." && pwd)
TMP=$(cd "$(mktemp -d)" && pwd)
trap 'rm -rf "${TMP:?}"' EXIT
mkdir -p "$TMP/bin"

cat >"$TMP/skift" <<'STUB'
#!/usr/bin/env python3
import json, os, signal, sys, time
case = os.environ["FAKE_CASE"]
argv = sys.argv[1:]
with open(f"{case}/calls", "a") as f:
    f.write("skift " + " ".join(argv) + "\n")

def die(code, message):
    print(json.dumps({"code": code, "message": message}), file=sys.stderr)
    sys.exit(1)

def flags(name):
    return [argv[i + 1] for i, a in enumerate(argv) if a == name]

def flag(name):
    return (flags(name) or [""])[0]

def on(name):
    return os.path.exists(f"{case}/{name}")

def blip(name):
    """The file <name> holds how many more calls fail."""
    n = int(open(f"{case}/{name}").read()) if on(name) else 0
    if n:
        open(f"{case}/{name}", "w").write(str(n - 1))
    return n > 0

cmd = argv[0]
name = "-".join(argv[:2]) if cmd == "node" else cmd
if on(f"hang-{name}"):
    # A client whose server never answers. TERM doesn't end it either: under the wrapper's exit trap
    # it starts with TERM ignored.
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    time.sleep(60)
if on(f"answer-{name}"):
    print(open(f"{case}/answer-{name}").read())
    sys.exit(0)
if on("down"):
    die("unavailable", "connection refused")
state = json.load(open(f"{case}/skift.json"))
nodes = state["nodes"]

def save():
    json.dump(state, open(f"{case}/skift.json", "w"))

def lease_of(lease):
    for n in nodes:
        if lease and n.get("lease") == lease:
            return n
    die("failed_precondition", f"lease {lease}: lease is not live")

def view(n):
    out = {k: v for k, v in n.items() if k not in ("comments", "lease", "blocked")}
    out["status"] = "open"
    if n.get("lease"):
        out["claimed"] = True
    elif not n.get("blocked"):
        out["ready"] = True
    return out

if cmd == "node" and argv[1] == "list":
    print(json.dumps({"nodes": [view(n) for n in nodes if all(l in n["labels"] for l in flags("-l"))]}))
elif cmd == "node" and argv[1] == "show":
    n = next((n for n in nodes if n["reference"] == argv[2]), None)
    if not n:
        die("not_found", "no such node")
    unresolved = [c for c in n["comments"] if "resolved_at" not in c]
    hint = {"unresolved": len(unresolved), "latest_at": "2026-12-05T10:00:00.645479Z"} if unresolved else {}
    out = {"node": view(n), "inputs": {}, "usage": {}, "comments_hint": hint}
    if n["comments"]:
        out["comments"] = n["comments"]
    print(json.dumps(out))
elif cmd == "claim":
    again = next((n for n in nodes if n.get("claim_id") == flag("--request-id") and n.get("lease")), None)
    if again:
        print(json.dumps({"node": view(again), "lease": {"id": again["lease"]}}))
        sys.exit(0)
    found = [n for n in nodes if "ready" in view(n) and all(l in n["labels"] for l in flags("-l"))]
    if on("claim-taken"):
        found = []
    if on("claim-ignores-filters"):
        found = nodes[1:]
    if not found:
        print("{}")
        sys.exit(0)
    n = found[0]
    n["lease"] = "LEASE-" + n["reference"]
    n["claim_id"] = flag("--request-id")
    if on("claim-finds-it-relabelled"):
        n["labels"].append("mine")
    if on("claim-finds-it-worked"):
        n["comments"].append({"id": "c0", "body": "```yaml\n# almanac-case\n```\n"})
    save()
    if on("claim-lands-then-hangs"):
        os.remove(f"{case}/claim-lands-then-hangs")
        time.sleep(60)
    if on("claim-slow"):
        open(f"{case}/claim-landed", "w").close()
        time.sleep(5)
    print(json.dumps({"node": view(n), "lease": {"id": n["lease"]}, "comments": {}}))
elif cmd == "comment":
    if blip("comment-blips"):
        die("unavailable", "connection refused")
    body = sys.stdin.read() if argv[2] == "-" else argv[2]
    if on("lease-dies"):
        for n in nodes:
            n.pop("lease", None)
        save()
    n = lease_of(flag("--lease"))
    if n["reference"] != argv[1]:
        die("failed_precondition", "lease is not the node's current lease")
    if flag("--request-id") not in state["requests"]:
        state["requests"].append(flag("--request-id"))
        n["comments"].append({"id": "c", "body": body})
    save()
    print(json.dumps({"event_count": 1, "request_id": flag("--request-id")}))
elif cmd == "release":
    if on("release-fails"):
        die("unavailable", "connection refused")
    n = lease_of(argv[1])
    del n["lease"]
    state["released"].append(flag("--reason"))
    save()
    print(json.dumps({"lease": {"id": argv[1], "release_reason": flag("--reason")}}))
else:
    die("invalid_argument", f"the fake has no {cmd}")
STUB

# claude: logs its argv, then behaves as the claude-mode file says. The case directory and the files
# in it come from the prompt, the way a real run learns them.
cat >"$TMP/bin/claude" <<'STUB'
#!/usr/bin/env bash
printf 'claude %s\n' "$*" >>"$FAKE_CASE/calls"
case "$1 $2" in
  "auth status") echo '{"loggedIn":true}'; exit 0 ;;
  "plugin list") echo '[{"id":"pstack@stub","enabled":true}]'; exit 0 ;;
esac
env >"$FAKE_CASE/claude-env"
dir=$(grep -oE '\.scratch/skift-[A-Za-z0-9-]+' <<<"$2" | head -1 || true)
mode=$(cat "$FAKE_CASE/claude-mode" 2>/dev/null || echo ok)
if [ -n "$dir" ]; then
  cp "$dir/node.json" "$FAKE_CASE/node-seen.json"
  case $mode in
    no-comment) ;;
    image) printf '![x](https://example.test/x)\n```yaml\n# almanac-case\n```\n' >"$dir/comment.md" ;;
    no-block) echo 'looks fine to me' >"$dir/comment.md" ;;
    *) printf 'The cause.\n\n```yaml\n# almanac-case\nclose:\n  1: completed\n```\n' >"$dir/comment.md" ;;
  esac
fi
case $mode in
  hang | stubborn)
    trap 'echo stopped >"$FAKE_CASE/claude-stopped"; exit 143' TERM
    [ "$mode" = hang ] || trap '' TERM
    echo "$$" >"$FAKE_CASE/claude-pid"
    touch "$FAKE_CASE/claude-started"
    for _ in $(seq 300); do sleep 0.1; done
    ;;
esac
echo '{"type":"system","subtype":"init","model":"stub"}'
is_error=false
[ "$mode" != error ] || is_error=true
[[ $mode != error-on-1 || $2 != *'brineworks#1 '* ]] || is_error=true
printf '{"type":"result","subtype":"success","is_error":%s,"num_turns":1,"total_cost_usd":0,"usage":{},"permission_denials":[],"result":"done"}\n' "$is_error"
STUB

cat >"$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >>"$FAKE_CASE/calls"
case "$1 $2" in "issue list") echo '[{"number":1,"url":"u1","comments":[]}]' ;; esac
STUB
cat >"$TMP/bin/op" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in "item list") echo '[]' ;; *) echo stub-token ;; esac
STUB
printf '#!/usr/bin/env bash\necho same\n' >"$TMP/bin/git"
# mise: gh is always installed; skift is when the case put it there.
cat >"$TMP/bin/mise" <<'STUB'
#!/usr/bin/env bash
printf 'mise %s (cwd %s)\n' "$*" "$PWD" >>"$FAKE_CASE/calls"
[ "$1" = which ] || exit 0
[ -x "$FAKE_CASE/installs/$2" ] || exit 1
echo "$FAKE_CASE/installs/$2"
STUB
printf '#!/usr/bin/env bash\n' >"$TMP/bin/sudo"
chmod +x "$TMP/bin"/* "$TMP/skift"
# Resolved before HOME moves, as in farmhand-run.test.sh.
ln -s "$(python3 -c 'import sys; print(sys.executable)')" "$TMP/bin/python3"
export PATH="$TMP/bin:$PATH" FARMHAND_SKIFT_RETRY_SECS=0

fails=0
check() {
  local name=$1 want=$2 got=$3
  if [ "$want" = "$got" ]; then
    echo "ok   $name"
  else
    echo "FAIL $name: want [$want] got [$got]"
    printf '%s\n' "${out:-}" | sed 's/^/     | /'
    fails=$((fails + 1))
  fi
}

# node <number> [extra label]...: a Bugsink report as almanac files one.
node() {
  local n=$1 labels
  shift
  labels=$(printf '%s\n' almanac "almanac-key:k$n" untrusted-input "$@" | jq -R . | jq -sc .)
  jq -nc --arg n "$n" --argjson labels "$labels" '{reference: "brineworks#\($n)", number: $n, title: "finding \($n)",
    body: "service: gog\ntool: calendar\n", priority: "p2", labels: $labels, created_at: "2026-12-01T00:00:00.1Z", comments: []}'
}
CASE=$'proof\n```yaml\n# almanac-case\nclose:\n  2: completed\n```\n'
# worked <node json> [comment]: the same node with a farmhand result, or another comment, on it.
worked() { jq -c --arg b "${2:-$CASE}" '.comments = [{id: "c0", body: $b}]' <<<"$1"; }

# fresh <node json>...: a new case directory holding these nodes and a copy of what the wrapper
# reads, since a run writes under its checkout's .scratch/.
cases=0
fresh() {
  cases=$((cases + 1))
  C="$TMP/case-$cases"
  repo="$C/repo"
  mkdir -p "$C/transcripts" "$C/home" "$C/installs" "$repo/scripts" "$repo/.claude" "$repo/runner"
  touch "$C/calls"
  printf '%s\n' "$@" | jq -s '{nodes: ., requests: [], released: []}' >"$C/skift.json"
  cp "$TMP/bin/gh" "$C/installs/gh"
  cp "$here"/farmhand-run "$here"/budget-check "$here"/almanac-gh "$repo/scripts/"
  [ ! -e "$here/farmhand-skift.sh" ] || cp "$here/farmhand-skift.sh" "$repo/scripts/"
  cp "$repo_root/budget.toml" "$repo/"
  cp "$repo_root/runner/mise.toml" "$repo/runner/"
  cp "$repo_root"/.claude/*.json "$repo/.claude/"
  jq -n --arg d "$repo" '{projects: {($d): {hasTrustDialogAccepted: true}}}' >"$C/home/.claude.json"
  export FAKE_CASE="$C" HOME="$C/home" SKIFT_BIN="$TMP/skift" ALMANAC_RUNNER_ENV="$C/env"
  export ALMANAC_WORK_LOG_DIR="$C/log" ALMANAC_BUDGET_TRANSCRIPTS="$C/transcripts" FARMHAND_SOURCE=skift
  unset FARMHAND_SKIFT_TIMEOUT_SECS
}
run_wrapper() {
  rc=0
  out=$("$repo/scripts/farmhand-run" "$@" 2>&1) || rc=$?
}
called() { grep -c "^$1" "$C/calls" || true; }
said() { grep -c -- "$1" <<<"$out" || true; }
marker() { if [ -e "$C/log/.last-ok-brineworks" ]; then echo marker; else echo none; fi; }
released() { jq -r '.released | join(",")' "$C/skift.json"; }
leases() { jq '[.nodes[] | select(.lease)] | length' "$C/skift.json"; }
comments() { jq --arg r "brineworks#$1" '[.nodes[] | select(.reference == $r) | .comments[]] | length' "$C/skift.json"; }
# crashes <number>: the crash comments on a node.
crashes() { jq --arg r "brineworks#$1" '[.nodes[] | select(.reference == $r) | .comments[] | select(.body | startswith("# almanac-crash\n"))] | length' "$C/skift.json"; }
# start_wrapper <args>...: in the background, in a process group of its own, as systemd and a terminal
# run it. A background job ignores INT from the start unless job control is on.
start_wrapper() {
  set -m
  "$repo/scripts/farmhand-run" "$@" >"$C/out" 2>&1 &
  pid=$!
  set +m
}
wait_for() { for _ in $(seq 100); do [ ! -e "$C/$1" ] || return 0; sleep 0.1; done; }
reap_wrapper() {
  rc=0
  wait "$pid" || rc=$?
  out=$(cat "$C/out")
}
claude_alive() { if kill -0 "$(cat "$C/claude-pid")" 2>/dev/null; then echo alive; else echo gone; fi; }
claude_state() { cat "$C/claude-stopped" 2>/dev/null || echo running; }
# Every skift call that isn't a read.
writes() { grep '^skift' "$C/calls" | grep -cv '^skift node ' || true; }

# The setting.
fresh "$(node 1)"
unset FARMHAND_SOURCE
run_wrapper --when-idle brineworks
check "default-is-github" "0 marker 0 1 1" "$rc $(marker) $(called skift) $(called 'gh issue list') $(called 'claude -p /farmhand brineworks (')"

fresh "$(node 1)"
export FARMHAND_SOURCE=linear
run_wrapper --when-idle brineworks
check "unknown-source" "1 none 0 0 1" "$rc $(marker) $(called skift) $(called 'claude -p') $(said 'FARMHAND_SOURCE is not github or skift')"

# One whole case: claim that node, run, write the result, let go. Nothing else touches the graph.
fresh "$(node 1)"
run_wrapper --when-idle brineworks
check "works-a-node" "0 marker 1 gate 0 0" "$rc $(marker) $(comments 1) $(released) $(leases) $(called 'gh issue')"
check "only-claim-comment-release" "claim,comment,release" \
  "$(grep '^skift' "$C/calls" | awk '$2 != "node" {print $2}' | paste -sd, -)"
check "claim-names-the-node-by-key" "1" "$(called 'skift claim -p brineworks -l almanac -l almanac-key:k1 --ttl 1h ')"
check "prompt-names-the-node" "1" "$(called 'claude -p /farmhand brineworks#1 .*\.claude/skills/farmhand/skift-node\.md')"
check "run-sees-the-node" "brineworks#1 service: gog" "$(jq -r '"\(.node.reference) \(.node.body | split("\n")[0])"' "$C/node-seen.json" 2>/dev/null || true)"
check "run-never-sees-the-lease" "0 0" "$(grep -c LEASE "$C/claude-env" || true) $(grep '^claude -p' "$C/calls" | grep -c LEASE || true)"
check "says-untrusted-input" "1" "$(said 'brineworks#1 is labelled untrusted-input')"

# What it may take. An almanac label alone is not a report: the taskwarrior import put it on plain
# follow-up tasks. Only a node almanac filed carries almanac-key.
gate=$(node 4 | jq -c '.assignee_kind = "user"')
task=$(node 5 | jq -c '.labels = ["almanac"]')
blocked=$(node 6 | jq -c '.blocked = true')
fresh "$(node 2 mine)" "$(worked "$(node 3)")" "$gate" "$task" "$blocked" "$(node 7)"
run_wrapper --when-idle brineworks
check "takes-only-what-it-may" "0 gate 1 1 0" "$rc $(released) $(comments 7) $(called 'skift claim') $(comments 2)"

fresh "$(node 2 mine)" "$(node 8 ' Mine')" "$(worked "$(node 3)")" "$gate" "$task" "$blocked"
run_wrapper --when-idle brineworks
check "nothing-it-may-take" "0 marker 0 0 1" "$rc $(marker) $(writes) $(called 'claude -p') $(said 'skip: no unworked almanac nodes in brineworks')"

# Priority first, then the oldest, as skift orders its own ready set.
fresh "$(node 10)" "$(node 9)" "$(node 12 | jq -c '.priority = "p1"')"
run_wrapper brineworks
check "most-urgent-first" "1 0 0" "$(comments 12) $(comments 9) $(comments 10)"
fresh "$(node 10)" "$(node 9)"
run_wrapper brineworks
check "then-oldest" "1 0" "$(comments 9) $(comments 10)"

# A plain comment is not a result, and a result somebody resolved asks for another pass.
fresh "$(worked "$(node 1)" 'look at the retry too')"
run_wrapper brineworks
check "plain-comment-is-unworked" "0 2" "$rc $(comments 1)"
fresh "$(worked "$(node 1)" | jq -c '.comments[0].resolved_at = "2026-12-06T00:00:00Z"')"
run_wrapper brineworks
check "resolved-result-is-unworked" "0 2" "$rc $(comments 1)"

# The budget rule is asked before the claim, and a busy day still refreshes the awaiting file, which
# checks/almanac-awaiting reads unchanged.
held=$'x\n```yaml\n# almanac-case\nclose:\n  3: hold until brined-almanac#57\n```\n'
fresh "$(node 1)" "$(worked "$(node 2)")" "$(worked "$(node 3)" "$held")"
touch "$C/transcripts/live.jsonl"
run_wrapper --when-idle brineworks
check "budget-before-claim" "0 marker 0 0" "$rc $(marker) $(writes) $(called 'claude -p')"
check "awaiting-file" "2 2:null 3:brined-almanac#57 brineworks#2 2026-12-05T10:00:00Z" \
  "$(jq -r '"\(.count) \([.reports[] | "\(.number):\(.hold)"] | join(" ")) \(.reports[0].url) \(.reports[0].latest_comment_at)"' "$C/log/.awaiting-brineworks" 2>/dev/null || true)"
cp "$C/log/.awaiting-brineworks" "$C/awaiting-both" 2>/dev/null || true
check "awaiting-check-reads-it" "1" "$( (jq '.reports |= map(select(.hold == null)) | .count = 1' "$C/awaiting-both" >"$C/log/.awaiting-brineworks" \
  && ALMANAC_WORK_REPOS=brineworks "$repo_root/checks/almanac-awaiting") 2>&1 | grep -c 'WARNING - brineworks 1 waiting (#2 ' || true)"

# One worker per repository: a lease covers one node, so a claim on another one means wait.
fresh "$(node 1)" "$(node 2 | jq -c '.lease = "someone"')"
run_wrapper --when-idle brineworks
check "another-worker-holds-the-repo" "0 marker 0 0 1" "$rc $(marker) $(writes) $(called 'claude -p') $(said 'another worker holds brineworks#2')"

# Between the read and the claim the node can go, or change.
fresh "$(node 1)"
touch "$C/claim-taken"
run_wrapper --when-idle brineworks
check "taken-first" "0 marker 0 1" "$rc $(marker) $(called 'claude -p') $(said 'skip: brineworks#1 was taken')"

fresh "$(node 1)" "$(node 2 mine)"
touch "$C/claim-ignores-filters"
run_wrapper --when-idle brineworks
check "wrong-node-is-let-go" "1 none 0 preempted 0 0" "$rc $(marker) $(called 'claude -p') $(released) $(leases) $(comments 2)"

# One that farmhand could take, but not the one it read: its own report is still there for the next tick.
fresh "$(node 1)" "$(node 2)"
touch "$C/claim-ignores-filters"
run_wrapper --when-idle brineworks
check "another-report-is-let-go" "1 none 0 preempted 0" "$rc $(marker) $(called 'claude -p') $(released) $(leases)"

fresh "$(node 1)"
touch "$C/claim-finds-it-relabelled"
run_wrapper --when-idle brineworks
check "relabelled-is-let-go" "1 none 0 preempted 0" "$rc $(marker) $(called 'claude -p') $(released) $(leases)"

fresh "$(node 1)"
touch "$C/claim-finds-it-worked"
run_wrapper --when-idle brineworks
check "worked-before-the-claim" "0 marker 0 preempted 0 1" \
  "$rc $(marker) $(called 'claude -p') $(released) $(leases) $(said 'skip: brineworks#1 was worked before the claim')"

# A claim can't tell two ready nodes with one almanac-key apart, so neither is claimed and the rest
# of the queue still gets worked.
twin=$(node 2 | jq -c '.labels[1] = "almanac-key:k1"')
fresh "$(worked "$(node 1)")" "$twin" "$(node 3)"
run_wrapper --when-idle brineworks
check "shared-key-is-passed-over" "0 marker gate 1 0 1" \
  "$rc $(marker) $(released) $(comments 3) $(comments 2) $(said 'passing over brineworks#2: .* shares its almanac-key')"

fresh "$(worked "$(node 1)")" "$twin"
run_wrapper --when-idle brineworks
check "only-shared-keys-left" "1 none 0 0 1" \
  "$rc $(marker) $(writes) $(called 'claude -p') $(said 'nothing left to claim in brineworks')"

# Only a ready node can be claimed, so a blocked twin is in nobody's way.
fresh "$(node 1 | jq -c '.blocked = true')" "$twin"
run_wrapper --when-idle brineworks
check "blocked-twin-does-not-count" "0 marker gate 1" "$rc $(marker) $(released) $(comments 2)"

# An answer that isn't one fails the tick and says so. {} is how skift says "no nodes" and "nothing
# to claim".
fresh
echo '{}' >"$C/answer-node-list"
run_wrapper --when-idle brineworks
check "empty-list-is-no-work" "0 marker 1" "$rc $(marker) $(said 'skip: no unworked almanac nodes')"

for answer in '{"code":"internal","message":"boom"}' null '[]' '"x"' '' 'not json' '{"nodes":{"a":1}}' '{"nodes":[null]}' \
  '{"nodes":[{"title":"no reference"}]}' '{"items":[]}'; do
  fresh "$(node 1)"
  printf '%s' "$answer" >"$C/answer-node-list"
  run_wrapper --when-idle brineworks
  check "odd-list [$answer]" "1 none 0 1 0" \
    "$rc $(marker) $(called 'claude -p') $(said 'did not answer node list with a list of nodes') $(said 'more than one page')"
done

fresh "$(node 1)"
echo "{\"nodes\":[$(node 1 | jq -c '.ready = true')],\"next_page_token\":\"abc\"}" >"$C/answer-node-list"
run_wrapper --when-idle brineworks
check "more-than-one-page" "1 none 0 1" "$rc $(marker) $(writes) $(said 'more than one page of almanac nodes in brineworks')"

for answer in '{"code":"internal","message":"boom"}' null "$(jq -nc --argjson n "$(node 9)" '{node: $n}')"; do
  fresh "$(node 1)"
  printf '%s' "$answer" >"$C/answer-node-show"
  run_wrapper --when-idle brineworks
  check "odd-node [${answer:0:30}]" "1 none 0 0" "$rc $(marker) $(writes) $(called 'claude -p')"
done

# The second read of the node comes after the claim.
fresh "$(node 1)"
cat >"$C/skift-odd-after-claim" <<STUB
#!/usr/bin/env bash
[ "\$1" != claim ] || echo null >"$C/answer-node-show"
exec "$TMP/skift" "\$@"
STUB
chmod +x "$C/skift-odd-after-claim"
export SKIFT_BIN="$C/skift-odd-after-claim"
run_wrapper --when-idle brineworks
check "odd-node-after-the-claim" "1 none 0 crash 0 0" "$rc $(marker) $(called 'claude -p') $(released) $(leases) $(comments 1)"

for answer in null '{"code":"internal","message":"boom"}' '{"lease":{}}' ''; do
  fresh "$(node 1)"
  printf '%s' "$answer" >"$C/answer-claim"
  run_wrapper --when-idle brineworks
  check "odd-claim [$answer]" "1 none 0 1" "$rc $(marker) $(called 'claude -p') $(said 'did not answer the claim of brineworks#1 with a lease')"
done

# Every way out lets go of the node, and a run that ended without a result leaves a crash comment.
for mode in error no-comment image no-block; do
  fresh "$(node 1)"
  echo "$mode" >"$C/claude-mode"
  run_wrapper --when-idle brineworks
  check "lets-go [$mode]" "1 none 1 1 crash 0" "$rc $(marker) $(comments 1) $(crashes 1) $(released) $(leases)"
done
check "refused-comment-is-kept" "1" "$({ find "$repo/.scratch" -name comment.md 2>/dev/null || true; } | wc -l | tr -d ' ')"

for sig in TERM INT HUP; do
  fresh "$(node 1)"
  echo hang >"$C/claude-mode"
  start_wrapper --when-idle brineworks
  wait_for claude-started
  kill "-$sig" "$pid" 2>/dev/null || true
  reap_wrapper
  check "lets-go-on-$sig" "yes none 1 1 crash 0 stopped" \
    "$([ "$rc" -gt 128 ] && echo yes || echo "$rc") $(marker) $(comments 1) $(crashes 1) $(released) $(leases) $(claude_state)"
done

# A report that crashes every run is worked once, and the rest of the queue still gets its turn.
# Resolving the crash comment is how it gets another try.
fresh "$(node 1)" "$(node 2)"
echo error-on-1 >"$C/claude-mode"
run_wrapper --when-idle brineworks
check "crash-fails-its-tick" "1 none crash 1 0" "$rc $(marker) $(released) $(crashes 1) $(comments 2)"
run_wrapper --when-idle brineworks
check "crashed-node-is-passed-over" "0 marker crash,gate 1 1 0" "$rc $(marker) $(released) $(comments 1) $(comments 2) $(crashes 2)"
run_wrapper --when-idle brineworks
check "crashed-node-starts-no-session" "1 2 1" "$rc $(called 'claude -p') $(said '1 crashed almanac nodes in brineworks (brineworks#1)')"
check "crashed-node-is-awaiting" "1 2" "$(jq -r '[.reports[].number] | join(" ")' "$C/log/.awaiting-brineworks")"
jq '.nodes[0].comments[0].resolved_at = "2026-12-06T00:00:00Z"' "$C/skift.json" >"$C/resolved" && mv "$C/resolved" "$C/skift.json"
echo ok >"$C/claude-mode"
run_wrapper --when-idle brineworks
check "resolved-crash-is-tried-again" "0 crash,gate,gate 2 1" "$rc $(released) $(comments 1) $(crashes 1)"

# A failure that isn't the report's, such as a lapsed sign-in, crashes every run. It may park three
# nodes and no more, and no later tick counts as clean, not even one the budget would have skipped.
resolve_all() { jq '.nodes[].comments[].resolved_at = "2026-12-06T00:00:00Z"' "$C/skift.json" >"$C/resolved" && mv "$C/resolved" "$C/skift.json"; }
fresh "$(node 1)" "$(node 2)" "$(node 3)" "$(node 4)" "$(node 5)"
echo error >"$C/claude-mode"
rcs=""
for _ in 1 2 3 4 5 6; do
  run_wrapper --when-idle brineworks
  rcs="$rcs$rc"
done
check "outside-failure-parks-three" "111111 none 3 1 1 1 0 0" \
  "$rcs $(marker) $(called 'claude -p') $(crashes 1) $(crashes 2) $(crashes 3) $(comments 4) $(comments 5)"
check "outside-failure-says-what-to-do" "1" \
  "$(said '3 crashed almanac nodes in brineworks (brineworks#1 brineworks#2 brineworks#3).*resolve their almanac-crash comments')"
check "outside-failure-is-awaiting" "3" "$(jq .count "$C/log/.awaiting-brineworks")"
touch "$C/transcripts/live.jsonl"
run_wrapper --when-idle brineworks
check "outside-failure-on-a-busy-day" "1 none 3" "$rc $(marker) $(called 'claude -p')"
rm "$C/transcripts/live.jsonl"
resolve_all
echo ok >"$C/claude-mode"
run_wrapper --when-idle brineworks
check "outside-failure-cleared" "0 marker 2" "$rc $(marker) $(comments 1)"

# With fewer than three nodes, the tick that finds only crashed ones left fails. A result that waits on
# a decision doesn't hide them.
fresh "$(node 1)" "$(worked "$(node 2)")"
echo error >"$C/claude-mode"
run_wrapper --when-idle brineworks
run_wrapper --when-idle brineworks
check "short-queue-all-crashed" "1 none 1 1" "$rc $(marker) $(called 'claude -p') $(said '1 crashed almanac nodes in brineworks (brineworks#1)')"

# A signal can land after the server took the claim and before the wrapper read the answer. systemd
# signals the whole unit, so the skift call dies with it, and the lease id has to be asked for again.
fresh "$(node 1)"
touch "$C/claim-slow"
start_wrapper --when-idle brineworks
wait_for claim-landed
kill -TERM -- "-$pid"
reap_wrapper
check "lets-go-mid-claim" "143 crash 0 0" "$rc $(released) $(leases) $(called 'claude -p')"

# A dry run holds no lease, and its session still ends with it.
fresh "$(node 1)"
echo hang >"$C/claude-mode"
start_wrapper brineworks --dry-run
wait_for claude-started
kill -TERM "$pid"
reap_wrapper
check "killed-dry-run-stops-the-session" "143 stopped 0" "$rc $(claude_state) $(writes)"

# A session that ignores TERM is killed.
fresh "$(node 1)"
echo stubborn >"$C/claude-mode"
start_wrapper brineworks
wait_for claude-started
kill -TERM "$pid"
reap_wrapper
check "stubborn-session-is-killed" "143 gone crash 0" "$rc $(claude_alive) $(released) $(leases)"

# A server that takes the call and never answers. Each call has a limit, and the claim is asked again
# under the same request id, so a lease it did grant is found and let go.
fresh "$(node 1)"
touch "$C/hang-node-list"
export FARMHAND_SKIFT_TIMEOUT_SECS=2
run_wrapper --when-idle brineworks
check "list-hangs" "1 none 0 1" "$rc $(marker) $(called 'claude -p') $(said 'skift node did not answer in 2s')"

fresh "$(node 1)"
touch "$C/claim-lands-then-hangs"
export FARMHAND_SKIFT_TIMEOUT_SECS=2
run_wrapper --when-idle brineworks
check "claim-hangs-after-landing" "1 none 0 crash 0 1" \
  "$rc $(marker) $(called 'claude -p') $(released) $(leases) $(sed -n 's/^skift claim.*--request-id //p' "$C/calls" | sort -u | wc -l | tr -d ' ')"

fresh "$(node 1)"
touch "$C/hang-claim"
export FARMHAND_SKIFT_TIMEOUT_SECS=2
run_wrapper --when-idle brineworks
check "claim-always-hangs" "1 none 0 1" "$rc $(marker) $(called 'claude -p') $(said 'could not tell whether brineworks#1 was claimed; if it was, its lease runs out')"

fresh "$(node 1)"
touch "$C/hang-release"
export FARMHAND_SKIFT_TIMEOUT_SECS=2
run_wrapper --when-idle brineworks
check "release-hangs" "0 marker 1 3 1" "$rc $(marker) $(comments 1) $(called 'skift release') $(said 'could not release brineworks#1')"

# Nothing renews the lease. If it runs out under a run anyway, skift refuses the result, and the file
# is kept.
fresh "$(node 1)"
touch "$C/lease-dies"
run_wrapper --when-idle brineworks
check "outlives-its-lease" "1 none 0 0 1 1" \
  "$rc $(marker) $(comments 1) $(leases) $(said 'could not comment on brineworks#1; the comment is in') $(find "$repo/.scratch" -name comment.md | wc -l | tr -d ' ')"

# An answer that isn't a write is not one, even with a clean exit.
for answer in '{"code":"internal","message":"boom"}' null '{}' ''; do
  fresh "$(node 1)"
  printf '%s' "$answer" >"$C/answer-comment"
  run_wrapper --when-idle brineworks
  check "odd-comment-answer [$answer]" "1 none crash 0 0 1" \
    "$rc $(marker) $(released) $(leases) $(said ': commented on') $(said 'could not note the crash on brineworks#1')"
done

fresh "$(node 1)"
echo 2 >"$C/comment-blips"
run_wrapper brineworks
check "comment-retried-as-one-write" "0 1 3 1" \
  "$rc $(comments 1) $(called 'skift comment') $(sed -n 's/^skift comment.*--request-id //p' "$C/calls" | sort -u | wc -l | tr -d ' ')"

fresh "$(node 1)"
touch "$C/release-fails"
run_wrapper --when-idle brineworks
check "release-failure-is-said" "0 marker 1 1" "$rc $(marker) $(comments 1) $(said 'could not release brineworks#1')"

# No fallback to GitHub, and no repository outside the fair-game list.
fresh "$(node 1)"
touch "$C/down"
run_wrapper --when-idle brineworks
check "skift-down" "1 none 0 0" "$rc $(marker) $(called 'claude -p') $(called 'gh issue')"

fresh "$(node 1)"
run_wrapper --when-idle brined-almanac
check "not-fair-game" "1 0 0 1" "$rc $(called skift) $(called 'claude -p') $(said 'brined-almanac is not a fair-game repository')"

# A person can still point it at one GitHub issue. Nothing is claimed for that.
fresh "$(node 1)"
run_wrapper https://github.com/technicalpickles/brineworks/issues/1
check "issue-url-is-still-github" "0 0 1" "$rc $(called skift) $(called 'claude -p /farmhand https://github.com/technicalpickles/brineworks/issues/1 (')"

fresh "$(node 1)"
run_wrapper brineworks --dry-run
check "dry-run-writes-nothing" "0 0 1 1" "$rc $(writes) $(called 'claude -p /farmhand brineworks#1 --dry-run ') $(said 'dry run: .*comment.md was not posted')"

# Runner mode: skift is the binary mise installed, as gh is, and a runner without one fails loudly.
runner_env() {
  printf 'op-token' >"$C/op-token"
  printf 'OP_TOKEN_FILE=%s\nFARMHAND_SOURCE=skift\n' "$C/op-token" >"$C/env"
  unset FARMHAND_SOURCE SKIFT_BIN
}
fresh "$(node 1)"
runner_env
cp "$TMP/skift" "$C/installs/skift"
run_wrapper --when-idle brineworks
check "runner-works-a-node" "0 marker 1 gate 1 0" \
  "$rc $(marker) $(comments 1) $(released) $(called 'mise which skift') $(grep '^mise' "$C/calls" | grep -c "(cwd $repo" || true)"

fresh "$(node 1)"
runner_env
run_wrapper --when-idle brineworks
check "runner-without-skift" "1 none 0 1" "$rc $(marker) $(called 'claude -p') $(said 'mise has no skift')"

[ "$fails" -eq 0 ] || exit 1
