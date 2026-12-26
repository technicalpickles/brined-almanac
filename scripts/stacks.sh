# shellcheck shell=bash
# The two prod stacks, sourced by scripts/deploy, scripts/restore, scripts/restore-drill and
# scripts/switch.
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
# live-stack there, as rust, go, or switching-to-<one> and the switch's id. No file means rust.
live_stack() {
  local live=''
  if [[ -e $1/live-stack ]]; then
    read -r live _ <"$1/live-stack" || true
    echo "${live:-unreadable}"
  else
    echo rust
  fi
}

# live_go PROJECT: prints the id of a running Go almanac that files for real, and nothing for one
# that is a read-only dry run. The template prints an x per setting, never the environment, which
# holds the tokens. Fails when docker cannot say.
live_go() {
  local id marks
  for id in $(docker ps -q --filter "label=com.docker.compose.project=$1" --filter label=com.docker.compose.service=almanac || echo failed); do
    [[ $id != failed ]] || return 1
    marks=$(docker inspect --format '{{range .Config.Env}}{{if or (eq . "ALMANAC_MODE=live") (eq . "ALMANAC_READ_ONLY=0")}}x{{end}}{{end}}' "$id") || return 1
    [[ $marks != xx ]] || echo "$id"
  done
}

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
