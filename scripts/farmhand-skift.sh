# shellcheck shell=bash
# The skift half of scripts/farmhand-run, sourced only when FARMHAND_SOURCE=skift and the target is
# a repository. It takes one node under a lease, keeps the lease while the run works, posts what the
# run wrote, and lets the node go. The run itself never calls skift: it reads node.json and writes
# comment.md in the case directory, and everything that reaches the graph goes through here.
#
# The only writes are claim, heartbeat, comment and release. Completing or dropping a node resolves
# or mutes a Bugsink issue, so that stays Josh's.
#
# Uses say, fail, skip, write_awaiting, repo_root, runner, log and reports from farmhand-run.
# shellcheck disable=SC2154

# Lost contact longer than this means somebody else may hold the node. The server's ceiling is 1h.
skift_ttl_secs=900
skift_beat_secs=${FARMHAND_HEARTBEAT_SECS:-300}
skift_ref="" skift_dir="" skift_key="" skift_lease="" skift_claiming=0 skift_holder="" skift_dry_run=0
skift_run_pid="" skift_beat_pid=""
# What the lease is released with. Every way out that isn't a posted result is a crash.
skift_reason=crash skift_detail="the run did not finish"

# takeable: what farmhand may claim. `claim` has no "not this label" filter, so this is decided here,
# before the claim and again on what came back. An almanac label alone is not a finding: the
# taskwarrior import put it on plain follow-up tasks. Almanac gives each node it files its own
# almanac-key:<hash> label.
# report: a node in the shape of a GitHub report, so write_awaiting reads both. Its comments start at
# the first unresolved almanac-case block: that is a farmhand result, and no block means unworked.
# skift gives a comment no time of its own, so each carries the node's latest.
# shellcheck disable=SC2016 # jq's variables, not the shell's.
skift_jq='
  def takeable($repo):
    (.labels // []) as $l
    | (.reference | test("^" + $repo + "#[0-9]+$"))
      and ($l | index("almanac")) != null and any($l[]; startswith("almanac-key:"))
      and (any($l[]; gsub("\\s"; "") | ascii_downcase == "mine") | not) and .assignee_kind != "user";
  def report:
    ((.comments_hint.latest_at // .node.created_at) | sub("\\.[0-9]+Z$"; "Z")) as $at
    | [.comments[]? | select(.resolved_at == null)] as $c
    | ($c | map(.body | test("(?m)^#[ \\t]*almanac-case")) | index(true)) as $first
    | {number: (.node.number | tonumber), url: .node.reference,
       key: first(.node.labels[] | select(startswith("almanac-key:"))),
       comments: (if $first == null then [] else $c[$first:] | map({createdAt: $at, body}) end)};
'

skift_cli() { "$skift_bin" "$@" -o json; }

# skift_retry <args>...: three tries, for a write that names its request id, so a lost answer can't
# write twice. Standard input is the file in $skift_stdin.
skift_retry() {
  local try
  for try in 1 2 3; do
    skift_cli "$@" <"${skift_stdin:-/dev/null}" >/dev/null && return 0
    [[ $try == 3 ]] || sleep "${FARMHAND_SKIFT_RETRY_SECS:-5}"
  done
  return 1
}

skift_setup() {
  local arg
  case $1 in
    brineworks | pickleclaw) ;;
    *) fail "$1 is not a fair-game repository, so nothing is claimed there" ;;
  esac
  for arg in "$@"; do [[ $arg != --dry-run ]] || skift_dry_run=1; done
  if ((runner)); then
    # As use_installed_gh does: mise's own binary, asked for from $HOME, never a shim.
    skift_bin=$(cd "$HOME" && { mise which skift 2>/dev/null || { mise install --yes --quiet >&2 && mise which skift; }; }) \
      || fail "mise has no skift, even after mise install; is it pinned in runner/mise.toml?"
  else
    skift_bin=${SKIFT_BIN:-$(command -v skift)} || fail "skift is not on PATH"
  fi
}

# Read-only. Sets reports (what farmhand may take, most urgent then oldest) and skift_holder.
skift_list_reports() {
  local page refs ref
  page=$(skift_cli node list -p "$1" -l almanac --status open --page-size 1000) \
    || fail "could not list almanac nodes in $1; not falling back to GitHub"
  jq -e '(.next_page_token // "") == ""' <<<"$page" >/dev/null || fail "more than one page of almanac nodes in $1"
  skift_holder=$(jq -r 'first(.nodes[]? | select(.claimed) | .reference) // empty' <<<"$page")
  refs=$(jq -r --arg repo "$1" "$skift_jq"'
    [.nodes[]? | select(.ready and takeable($repo))] | sort_by(.priority, (.number | tonumber)) | .[].reference' <<<"$page") \
    || fail "could not read the almanac nodes in $1"
  reports=$(for ref in $refs; do skift_cli node show "$ref" || exit 1; done | jq -sc "$skift_jq"'map(report)') \
    || fail "could not read the almanac nodes in $1"
  write_awaiting "$1"
}

# Prints the answer. `claim` takes filters and not a node, so the filter is the one label only that
# node has. The request id is fixed for the tick, so asking again returns the same lease.
skift_claim() {
  skift_cli claim -p "${skift_ref%%#*}" -l almanac -l "$skift_key" --ttl "${skift_ttl_secs}s" \
    --harness farmhand --session-ref "${log##*/}" --request-id "farmhand-claim-${log##*/}-$$"
}

# Claims the first unworked report.
skift_take() {
  local repo=$1 next claimed
  next=$(jq -c 'first(.[] | select(.comments | length == 0)) // empty' <<<"$reports")
  [[ -n $next ]] || skip "no unworked almanac nodes in $repo"
  # A lease covers one node. The contract allows one worker per repository.
  [[ -z $skift_holder ]] || skip "another worker holds $skift_holder"
  skift_ref=$(jq -r .url <<<"$next")
  skift_key=$(jq -r .key <<<"$next")

  if ! ((skift_dry_run)); then
    trap skift_let_go EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    skift_claiming=1
    claimed=$(skift_claim) || fail "could not claim $skift_ref"
    skift_lease=$(jq -r '.lease.id // empty' <<<"$claimed")
    skift_claiming=0
    [[ -n $skift_lease ]] || skip "$skift_ref was taken before the claim"
    if ! jq -e --arg repo "$repo" --arg ref "$skift_ref" "$skift_jq"'.node | .reference == $ref and takeable($repo)' \
      <<<"$claimed" >/dev/null; then
      skift_reason=preempted skift_detail="not a node farmhand may take"
      fail "asked for $skift_ref and got $(jq -r .node.reference <<<"$claimed"), or it changed; letting it go"
    fi
    say "claimed $skift_ref"
  fi

  skift_dir=".scratch/skift-${skift_ref/\#/-}-$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$repo_root/$skift_dir"
  skift_cli node show "$skift_ref" >"$repo_root/$skift_dir/node.json" || fail "could not read $skift_ref"
  if jq -e "$skift_jq"'report | .comments | length > 0' "$repo_root/$skift_dir/node.json" >/dev/null; then
    skift_reason=preempted skift_detail="worked by someone else before the claim"
    skip "$skift_ref was worked before the claim"
  fi
  # The worker contract says a worker with a network doesn't take these. farmhand does, comment-only,
  # as it does the same reports from GitHub: docs/workflows.md, farmhand's "Known gap".
  if jq -e '.node.labels | index("untrusted-input")' "$repo_root/$skift_dir/node.json" >/dev/null; then
    say "$skift_ref is labelled untrusted-input; working it comment-only (known gap, brined-almanac#70)"
  fi
}

# skift_prompt [extra args]...
skift_prompt() {
  printf '/farmhand %s (unattended: started by scripts/farmhand-run, run log %s.jsonl. This report is a skift node: read .claude/skills/farmhand/skift-node.md first. The node is %s/node.json and the comment goes in %s/comment.md)' \
    "$skift_ref${*:+ $*}" "$log" "$skift_dir" "$skift_dir"
}

# skift_run <command>...: the run, with the lease renewed beside it. It runs in the background so a
# signal is handled at once and not when the run ends.
skift_run() {
  "$@" >"$log.jsonl" 2>"$log.err" &
  skift_run_pid=$!
  if [[ -n $skift_lease ]]; then
    skift_keep_lease &
    skift_beat_pid=$!
  fi
  wait "$skift_run_pid" || true
  skift_run_pid=""
  skift_stop_beat
  if [[ -e $log.lease-lost ]]; then
    skift_lease=""
    fail "lost the lease on $skift_ref, so the run was stopped and nothing was posted: $(<"$log.lease-lost")"
  fi
}

skift_keep_lease() {
  local last=$SECONDS err nap=""
  trap '[[ -z $nap ]] || kill "$nap" 2>/dev/null; exit 0' TERM
  while :; do
    sleep "$skift_beat_secs" >/dev/null 2>&1 &
    nap=$!
    wait "$nap" || true
    if err=$(skift_cli heartbeat "$skift_lease" --ttl "${skift_ttl_secs}s" 2>&1 >/dev/null); then
      last=$SECONDS
    elif [[ $err == *failed_precondition* ]] || ((SECONDS - last >= skift_ttl_secs)); then
      printf '%s\n' "$err" >"$log.lease-lost"
      skift_stop_run "$skift_run_pid"
      return
    else
      say "heartbeat on $skift_ref failed, trying again: $err" >&2
    fi
  done
}

# Not waited for: a heartbeat stuck on a dead network would hold up the release.
skift_stop_beat() {
  [[ -z $skift_beat_pid ]] || kill "$skift_beat_pid" 2>/dev/null || true
  skift_beat_pid=""
}

# Ten seconds to stop on its own.
skift_stop_run() {
  local _
  kill "$1" 2>/dev/null || return 0
  for _ in {1..100}; do
    kill -0 "$1" 2>/dev/null || return 0
    sleep 0.1
  done
  kill -KILL "$1" 2>/dev/null || true
}

# The comment is checked by code before it goes out, and the file stays in .scratch/ either way.
skift_post_result() {
  local file="$skift_dir/comment.md"
  if ((skift_dry_run)); then
    say "dry run: $file was not posted to $skift_ref"
    return 0
  fi
  skift_detail="the run ended without a comment that could be posted"
  [[ -s $repo_root/$file ]] || fail "the run wrote no $file"
  "$repo_root/scripts/almanac-gh" check-body "$repo_root/$file" || fail "refused $file"
  grep -qE '^#[[:blank:]]*almanac-case' "$repo_root/$file" || fail "refused $file: it has no almanac-case block"
  skift_stdin="$repo_root/$file" skift_retry comment "$skift_ref" - --lease "$skift_lease" --request-id "farmhand-$skift_lease" \
    || fail "could not comment on $skift_ref; the comment is in $file"
  say "commented on $skift_ref"
  skift_reason=gate skift_detail="result in the latest comment; waiting on a decision"
}

# The EXIT trap: every way out of the wrapper stops the run and lets the node go. An exit from inside
# the claim may have left a lease nobody read, so the claim is asked again for its id. A kill -9
# can't be caught, and the lease then runs out on its own.
skift_let_go() {
  local rc=$?
  trap - EXIT
  trap '' HUP INT TERM
  skift_stop_beat
  [[ -z $skift_run_pid ]] || skift_stop_run "$skift_run_pid"
  if ((skift_claiming)) && [[ -z $skift_lease ]]; then
    skift_lease=$(skift_claim | jq -r '.lease.id // empty') || say "could not tell whether $skift_ref was claimed" >&2
  fi
  if [[ -n $skift_lease ]]; then
    skift_retry release "$skift_lease" --reason "$skift_reason" --detail "$skift_detail (log ${log##*/})" \
      --request-id "farmhand-release-$skift_lease" \
      || say "could not release $skift_ref; its lease runs out within $((skift_ttl_secs / 60)) minutes" >&2
  fi
  exit "$rc"
}
