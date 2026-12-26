# shellcheck shell=bash
# The two prod stacks, and what the scripts that work on them share. Sourced, never run.
# select_stack rust|go sets what differs between them, as stack_* variables.
# shellcheck disable=SC2034
select_stack() {
  case $1 in
    rust)
      # What a printed command needs to name this stack.
      stack_flag=''
      stack_runbook=docs/runbooks/prod-on-the-mac.md
      stack_project=brined-almanac-prod
      stack_file=compose.prod.yaml
      stack_state_var=BRINED_ALMANAC_STATE
      stack_state_default=$HOME/.local/share/brined-almanac
      stack_image=brined-almanac
      stack_puller_image=brined-almanac-puller
      stack_containerfile=Containerfile
      # Its database, and the role that owns it.
      stack_db=almanac
      # Its newest migration. sqlx keeps the broker log's in the same table, from 20000000000001 up.
      stack_migration_sql='select coalesce(max(version), 0) from _sqlx_migrations where version < 20000000000000'
      ;;
    go)
      stack_flag=--go
      stack_runbook=docs/runbooks/go-prod.md
      stack_project=brined-almanac-go-prod
      stack_file=compose.go.prod.yaml
      stack_state_var=BRINED_ALMANAC_GO_STATE
      stack_state_default=$HOME/.local/share/brined-almanac-go
      stack_image=brined-almanac-go
      # The Rust stack's puller fills the directories both stacks read.
      stack_puller_image=''
      stack_containerfile=go.Containerfile
      stack_db=brined_almanac_go
      # goose keeps the broker log's versions apart, in deliveries_schema_version.
      stack_migration_sql='select coalesce(max(version_id), 0) from store_schema_version where is_applied'
      ;;
  esac
}

# inside DIR PARENT: DIR, an absolute path, is PARENT or under it. -ef compares inodes, so a symlink
# or another letter case cannot hide it.
inside() {
  local dir=$1
  while [[ ! $dir -ef $2 ]]; do
    [[ $dir != / ]] || return 1
    dir=$(dirname "$dir")
  done
}

# live_stack RUST-STATE-DIR: which stack is meant to file for real. scripts/switch writes it to
# live-stack there, as rust, go, or switching-to-<one>, and then the id of the switch that did it.
# Mid-switch the id of the one before follows. No file means rust.
live_stack() {
  local live=''
  if [[ -e $1/live-stack ]]; then
    read -r live _ <"$1/live-stack" || true
    echo "${live:-unreadable}"
  else
    echo rust
  fi
}

# live_go PROJECT [-a]: prints the id of a running Go almanac that files for real, and nothing for
# one that is a read-only dry run. With -a, of a stopped one too, which would file if started. The
# template prints an x per setting, never the environment, which holds the tokens. Fails when docker
# cannot say.
live_go() {
  local id marks
  for id in $(docker ps -q ${2:+"$2"} --filter "label=com.docker.compose.project=$1" --filter label=com.docker.compose.service=almanac || echo failed); do
    [[ $id != failed ]] || return 1
    marks=$(docker inspect --format '{{range .Config.Env}}{{if or (eq . "ALMANAC_MODE=live") (eq . "ALMANAC_READ_ONLY=0")}}x{{end}}{{end}}' "$id") || return 1
    [[ $marks != xx ]] || echo "$id"
  done
}

# take_lock LINK: for as long as this script runs, or until drop_lock LINK. It fails when another
# process has it, with that pid in $lock_holder.
#
# The lock is a symlink whose target is the holder's pid and start time, so a killed run's lock is
# known to be stale, even when its pid is in use again.
process_id() { echo "$1 $(TZ=UTC LC_ALL=C ps -o lstart= -p "$1" | xargs)"; }
take_lock() {
  local link=$1 holder tries
  lock_holder=''
  lock_id=$(process_id $$)
  # With no start time in it, the lock would look held for good once this is gone.
  [[ $lock_id == *' '?* ]] || return 1
  for ((tries = 0; tries < 5; tries++)); do
    ! ln -s "$lock_id" "$link" 2>/dev/null || return 0
    holder=$(readlink "$link") || continue
    if [[ $(process_id "${holder%% *}" 2>/dev/null) == "$holder" ]]; then
      lock_holder=${holder%% *}
      return 1
    fi
    # Moved aside and looked at, since another run may have cleared the stale one and locked by now.
    mv "$link" "$link.$$" 2>/dev/null || continue
    [[ $(readlink "$link.$$") == "$holder" ]] || ln -s "$(readlink "$link.$$")" "$link"
    rm -f "$link.$$"
  done
  return 1
}
drop_lock() { [[ $(readlink "$1") != "$(process_id $$)" ]] || rm -f "$1"; }

# take_switch_lock RUST-STATE-DIR: held by a switch, and by a live deploy from its last look at the
# other stack until its almanac is up, so neither acts on what the other is changing. It goes when
# this script exits. scripts/switch gives the deploy it calls its own lock_id, in
# BRINED_ALMANAC_SWITCH_LOCK, and that deploy takes the lock over from it.
take_switch_lock() {
  switch_lock=$1/switch.lock lock_holder=''
  trap 'drop_lock "$switch_lock"' EXIT
  if [[ -n ${BRINED_ALMANAC_SWITCH_LOCK:-} && $(readlink "$switch_lock") == "$BRINED_ALMANAC_SWITCH_LOCK" ]]; then
    ln -s "$(process_id $$)" "$switch_lock.$$" || return 1
    mv -f "$switch_lock.$$" "$switch_lock"
    return
  fi
  take_lock "$switch_lock"
}
switch_lock_refusal() {
  if [[ -n $lock_holder ]]; then
    echo "a switch or another live deploy is running, as process $lock_holder"
  else
    echo "could not take the lock $switch_lock"
  fi
}

# reserve_port FIRST: prints the first loopback port from there on that is free and that no other
# rehearsal or drill on this machine has reserved, since they bind theirs only after a build. It is
# this script's until release_port. The lock is in /tmp, because TMPDIR can differ between sessions.
port_lock() { echo "${port_locks:-/tmp}/brined-almanac-port-$1.lock"; }
reserve_port() {
  local port
  for ((port = $1; port < $1 + 100; port++)); do
    take_lock "$(port_lock "$port")" || continue
    if ! nc -z 127.0.0.1 "$port" 2>/dev/null; then
      echo "$port"
      return
    fi
    release_port "$port"
  done
  echo "no free port from $1 to $((port - 1))" >&2
  return 1
}
release_port() { drop_lock "$(port_lock "$1")"; }

# shares_rust_state DIR RUST_DIR...: the Go state dir DIR, or its backups dir, is one of these Rust
# state dirs or its backups dir, or is inside one. Both stacks name a day's dump almanac-<date>.sql,
# so one would take the other's for its own.
shares_rust_state() {
  local own=$1 dir rust
  shift
  for dir in "$own" "$own/backups"; do
    [[ -d $dir ]] || continue
    # A dir that cannot be entered cannot be ruled out, so it counts as shared.
    dir=$(cd "$dir" && pwd -P) || return 0
    for rust in "$@"; do
      if inside "$dir" "$rust" || inside "$dir" "$rust/backups"; then return 0; fi
    done
  done
  return 1
}
