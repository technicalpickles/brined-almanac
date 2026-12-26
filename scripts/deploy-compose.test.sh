#!/usr/bin/env bash
set -euo pipefail

# compose.prod.yaml takes both image tags from BRINED_ALMANAC_TAG, and falls back to :prod when it
# is unset (every hand-typed ps, exec and logs). Renders the real file with stub values.

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Set but empty: deploy keeps no log, so these runs leave nothing in the real ~/.local/state.
export BRINED_ALMANAC_DEPLOY_LOG=

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# deploy compares state dirs with the default ones under HOME, so the real ones are never looked at.
# docker still finds its plugins.
export DOCKER_CONFIG=${DOCKER_CONFIG:-$HOME/.docker} HOME=$tmp/home
mkdir -p "$HOME"
printf 'ALMANAC_MODE=live\n' >"$tmp/prod.env"

render() {
  env -u BRINED_ALMANAC_TAG -u COMPOSE_PROJECT_NAME BRINED_ALMANAC_STATE="$tmp" "$@" \
    BRINED_ALMANAC_GITHUB_TOKEN=x BRINED_ALMANAC_GITHUB_ALERTS_TOKEN=x BRINED_ALMANAC_PULLER_KEY=x BRINED_ALMANAC_TIERS_SHA256=x \
    BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID=x BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET=x BRINED_ALMANAC_BUGSINK_DSN=x BRINED_ALMANAC_BUGSINK_API_TOKEN=x \
    docker compose -f compose.prod.yaml config --format json | jq -r '[.services.almanac.image, .services.puller.image] | join(" ")'
}

fails=0
check() {
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: want [$2] got [$3]"; fails=$((fails + 1)); fi
}

check "tag unset: both images are :prod" "brined-almanac:prod brined-almanac-puller:prod" "$(render)"
check "tag set: both images take it" "brined-almanac:abc1234 brined-almanac-puller:abc1234" "$(render BRINED_ALMANAC_TAG=abc1234)"

# The mode guard asks compose what ALMANAC_MODE the almanac gets, so it agrees with compose's
# env_file dialect, and so does the tasks-address check. Runs the real deploy against the real
# compose file: --rollback skips the clean tree check. A docker shim lets only `compose ... config`
# through to the real docker; any other call is logged and fails, so the test cannot touch the
# stack. A refusal names ALMANAC_MODE or the tasks address, and a pass reaches the docker ps that
# looks for a live Go almanac. A stub op refuses the tiers.toml fetch, for the runs that get there.
mkdir -p "$tmp/bin" "$tmp/state/transcripts"
: >"$tmp/state/known_hosts"
printf '#!/bin/sh\nexit 1\n' >"$tmp/bin/op"
real_docker=$(command -v docker)
cat >"$tmp/bin/docker" <<SHIM
#!/bin/sh
case "\$1 \$*" in
  "compose "*" config "*) exec "$real_docker" "\$@" ;;
esac
echo "docker \$*" >>"$tmp/docker-refused.log"
exit 97
SHIM
chmod +x "$tmp/bin/op" "$tmp/bin/docker"
: >"$tmp/docker-refused.log"
# mode_guard ENV [ADDRESS]: ENV is the prod.env body, ADDRESS the tasks-address line (default: a skift one).
mode_guard() {
  { printf '%b' "$1"; printf '%b' "${2-SKIFT_ADDRESS=http://skift.invalid\n}"; } >"$tmp/state/prod.env"
  local err
  err=$(env -u BRINED_ALMANAC_TAG -u COMPOSE_PROJECT_NAME PATH="$tmp/bin:$PATH" BRINED_ALMANAC_STATE="$tmp/state" BRINED_ALMANAC_OP_TOKEN=stub \
    scripts/deploy --rollback abc1234 2>&1 >/dev/null || true)
  if [[ $err == *ALMANAC_MODE* ]]; then
    echo refused
  elif [[ $err == *"no TASKCHAMPION_SYNC_URL or SKIFT_ADDRESS"* ]]; then
    echo no-address
  # The shim answers no docker call but compose config, so a run past these guards stops at the Go check.
  elif [[ $err == *"could not say whether a live Go almanac is running"* ]]; then
    echo passed
  else
    echo "other: $err"
  fi
}

for f in 'export ALMANAC_MODE=dry\n' '  ALMANAC_MODE=dry\n' 'ALMANAC_MODE=live\nALMANAC_MODE = dry\n' \
  'ALMANAC_MODE=live\nexport ALMANAC_MODE=dry\n' 'ALMANAC_MODE=Live\n' 'ALMANAC_MODE=\n' 'PULL_HOST=h\n' \
  'ALMANAC_MODE=live\nALMANAC_MODE=dry-run\n' 'ALMANAC_MODE="live\n'; do
  check "mode [$f]: refused" refused "$(mode_guard "$f")"
done
for f in 'ALMANAC_MODE=live\n' 'export ALMANAC_MODE=live\n' 'ALMANAC_MODE = live\n' 'ALMANAC_MODE=live # prod\n' \
  'ALMANAC_MODE="live"\n' "ALMANAC_MODE='live'\n" 'ALMANAC_MODE="live" # prod\n' 'ALMANAC_MODE=live\r\n' \
  'ALMANAC_MODE=dry-run\nALMANAC_MODE=live\n' 'ALMANAC_MODE=live\n#ALMANAC_MODE=dry\n'; do
  check "mode [$f]: passed" passed "$(mode_guard "$f")"
done

# The tasks address is whatever compose says the almanac gets, so any dialect it accepts passes.
for a in 'SKIFT_ADDRESS=http://skift.invalid\n' 'export SKIFT_ADDRESS=http://skift.invalid\n' 'SKIFT_ADDRESS = "http://skift.invalid"\n' \
  "TASKCHAMPION_SYNC_URL='http://tc.invalid' # sync\n" 'TASKCHAMPION_SYNC_URL=http://tc.invalid\r\n'; do
  check "address [$a]: passed" passed "$(mode_guard 'ALMANAC_MODE=live\n' "$a")"
done
for a in '' 'SKIFT_ADDRESS=\n' 'SKIFT_ADDRESS=x\nSKIFT_ADDRESS=\n' '#SKIFT_ADDRESS=http://skift.invalid\n' 'TASKCHAMPION_SYNC_URL=""\n'; do
  check "address [$a]: refused" no-address "$(mode_guard 'ALMANAC_MODE=live\n' "$a")"
done

check "the docker shim refused only the passing runs' docker ps" "15 15" \
  "$(wc -l <"$tmp/docker-refused.log" | tr -d ' ') $(grep -c '^docker ps -q --filter ' "$tmp/docker-refused.log")"

# A throwaway deploy checks what compose would start. These run the real deploy on the real
# compose.throwaway.yaml and on edited copies, through the same shim. --rollback builds nothing,
# and a run that passes the check stops at "no image", which the shim answers.
printf '# none\n' >"$tmp/state/tiers.toml"
good=$(cat compose.throwaway.yaml)
# throwaway_guard COMPOSE ADDRESS: COMPOSE is the compose file's text, ADDRESS the tasks-address line.
throwaway_guard() {
  printf '%s\n' "$1" | sed "s|file: compose.prod.yaml|file: $PWD/compose.prod.yaml|" >"$tmp/compose.yaml"
  printf 'ALMANAC_MODE=live\n%b' "$2" >"$tmp/state/prod.env"
  local err
  err=$(env -u BRINED_ALMANAC_TAG -u BRINED_ALMANAC_OP_TOKEN PATH="$tmp/bin:$PATH" BRINED_ALMANAC_STATE="$tmp/state" \
    BRINED_ALMANAC_COMPOSE_FILE="$tmp/compose.yaml" BRINED_ALMANAC_COMPOSE_PROJECT=drill BRINED_ALMANAC_PORT=18788 \
    scripts/deploy --rollback drill-old 2>&1 >/dev/null || true)
  if [[ $err == *"no image brined-almanac:drill-old"* ]]; then
    echo passed
  elif [[ $err == *"this is a throwaway run"* ]]; then
    sed -n 's/.* is set, but \(.*\)\. Nothing was built.*/\1/p' <<<"$err"
  else
    echo "other: $err"
  fi
}
skift='SKIFT_ADDRESS=http://skift:8080\n'
check "throwaway: compose.throwaway.yaml passes" passed "$(throwaway_guard "$good" "$skift")"
# shellcheck disable=SC2016
check "throwaway: prod's port is refused" "it publishes 127.0.0.1:8788, not only 127.0.0.1:18788" \
  "$(throwaway_guard "${good/'${BRINED_ALMANAC_PORT:?set it to a free port}'/8788}" "$skift")"
check "throwaway: prod's volume is refused" "volume brined-almanac-prod_pgdata is not the project's own" \
  "$(throwaway_guard "${good/$'\n  pgdata:\n'/$'\n  pgdata: { name: brined-almanac-prod_pgdata }\n'}" "$skift")"
check "throwaway: a mount outside the state dir is refused" "service backup mounts /prod-state/backups, outside the state dir" \
  "$(throwaway_guard "${good/'service: backup }'/$'service: backup }\n    volumes: !override ["/prod-state/backups:/backups"]'}" "$skift")"
for a in 'SKIFT_ADDRESS=https://skift.example.net\n' 'SKIFT_ADDRESS=http://skift:80@example.net\n' 'SKIFT_ADDRESS=/run/skift.sock\n'; do
  check "throwaway: a tasks side outside the project [$a] is refused" \
    "SKIFT_ADDRESS is not a service in the compose file, so the daemon would file to it" "$(throwaway_guard "$good" "$a")"
done
check "throwaway: a taskchampion server outside the project is refused" \
  "TASKCHAMPION_SYNC_URL is not a service in the compose file, so the daemon would file to it" \
  "$(throwaway_guard "$good" 'TASKCHAMPION_SYNC_URL=https://tc.example.net\n')"
# A service added to prod must reach the throwaway, or a drill stops matching prod.
services() { sed -n '/^services:/,/^[a-z]/s/^  \([a-z][a-z-]*\):$/\1/p' "$1" | grep -vx skift | sort | paste -sd ' ' -; }
check "throwaway: has every service prod has" "$(services compose.prod.yaml)" "$(services compose.throwaway.yaml)"
check "throwaway: the service list was read" "almanac backup db puller" "$(services compose.prod.yaml)"

# The Go stack, the same ways: the real deploy --go against the real compose.go.prod.yaml.
go_state=$tmp/go-state
mkdir -p "$go_state" "$tmp/state/host-state"
printf '# none\n' >"$go_state/tiers.toml"
: >"$tmp/docker-refused.log"
# go_guard ENV: ENV is the Go prod.env's body.
go_guard() {
  printf '%b' "$1" >"$go_state/prod.env"
  local out
  out=$(env -u BRINED_ALMANAC_TAG -u COMPOSE_PROJECT_NAME PATH="$tmp/bin:$PATH" BRINED_ALMANAC_STATE="$tmp/state" BRINED_ALMANAC_GO_STATE="$go_state" \
    BRINED_ALMANAC_OP_TOKEN=stub scripts/deploy --go --rollback abc1234 2>&1 || true)
  case $out in
    *"neither read-only"*) echo refused ;;
    *"must set SKIFT_ADDRESS"*) echo no-address ;;
    *"read-only dry run"*"could not fetch tiers.toml"*) echo read-only ;;
    # The shim answers no docker call but compose config, so a live deploy stops at the Rust check.
    *"deploy: LIVE"*"could not say whether the Rust almanac is running"*) echo live ;;
    *) echo "other: $out" ;;
  esac
}
address='SKIFT_ADDRESS=http://skift.invalid\n'
for f in '' 'ALMANAC_MODE=live\n' 'export ALMANAC_MODE="live" # as Rust\n' 'ALMANAC_READ_ONLY=1\nALMANAC_MODE=live\n' '#ALMANAC_READ_ONLY=0\nALMANAC_MODE=live\n'; do
  check "go mode [$f]: read-only" read-only "$(go_guard "$address$f")"
done
for f in 'ALMANAC_MODE=live\nALMANAC_READ_ONLY=0\n' 'export ALMANAC_READ_ONLY="0"\r\nALMANAC_MODE = live\r\n'; do
  check "go mode [$f]: live" live "$(go_guard "$address$f")"
done
for f in 'ALMANAC_READ_ONLY=0\n' 'ALMANAC_MODE=Live\nALMANAC_READ_ONLY=0\n' 'ALMANAC_MODE=live\nALMANAC_READ_ONLY=\n' 'ALMANAC_MODE=live\nALMANAC_READ_ONLY=no\n'; do
  check "go mode [$f]: refused" refused "$(go_guard "$address$f")"
done
for a in '' 'SKIFT_ADDRESS=\n' 'TASKCHAMPION_SYNC_URL=http://tc.invalid\n' "${address}TASKCHAMPION_SYNC_URL=http://tc.invalid\n"; do
  check "go address [$a]: refused" no-address "$(go_guard "$a")"
done
check "go: the shim refused only the two live checks' docker ps" "2 2" \
  "$(wc -l <"$tmp/docker-refused.log" | tr -d ' ') $(grep -c '^docker ps -q --filter ' "$tmp/docker-refused.log")"

go_good=$(cat compose.go.throwaway.yaml)
mkdir -p "$go_state/transcripts" "$go_state/host-state"
go_throwaway_guard() {
  printf '%s\n' "$1" | sed "s|file: compose.go.prod.yaml|file: $PWD/compose.go.prod.yaml|" >"$tmp/compose.yaml"
  printf 'ALMANAC_MODE=live\nALMANAC_READ_ONLY=0\n%b' "$2" >"$go_state/prod.env"
  local err
  err=$(env -u BRINED_ALMANAC_TAG -u BRINED_ALMANAC_OP_TOKEN PATH="$tmp/bin:$PATH" BRINED_ALMANAC_GO_STATE="$go_state" \
    BRINED_ALMANAC_COMPOSE_FILE="$tmp/compose.yaml" BRINED_ALMANAC_COMPOSE_PROJECT=drill \
    scripts/deploy --go --rollback drill-old 2>&1 >/dev/null || true)
  if [[ $err == *"no image brined-almanac-go:drill-old"* ]]; then
    echo passed
  elif [[ $err == *"this is a throwaway run"* ]]; then
    sed -n 's/.* is set, but \(.*\)\. Nothing was built.*/\1/p' <<<"$err"
  else
    echo "other: $err"
  fi
}
check "go throwaway: compose.go.throwaway.yaml passes" passed "$(go_throwaway_guard "$go_good" "$skift")"
check "go throwaway: a published port is refused" "it publishes 127.0.0.1:8790, and the Go stack publishes nothing" \
  "$(go_throwaway_guard "${go_good/$'service: db }\n'/$'service: db }\n    ports: ["127.0.0.1:8790:8790"]\n'}" "$skift")"
check "go throwaway: Go prod's volume is refused" "volume brined-almanac-go-prod_pgdata is not the project's own" \
  "$(go_throwaway_guard "${go_good/$'\n  pgdata:\n'/$'\n  pgdata: { name: brined-almanac-go-prod_pgdata }\n'}" "$skift")"
check "go throwaway: a tasks side outside the project is refused" \
  "SKIFT_ADDRESS is not a service in the compose file, so the daemon would file to it" "$(go_throwaway_guard "$go_good" 'SKIFT_ADDRESS=https://skift.example.net\n')"
check "go throwaway: api.github.com is the container itself" "api.github.com=127.0.0.1" \
  "$(env BRINED_ALMANAC_GO_STATE="$go_state" BRINED_ALMANAC_STATE="$go_state" \
    BRINED_ALMANAC_GITHUB_TOKEN=x BRINED_ALMANAC_GITHUB_ALERTS_TOKEN=x BRINED_ALMANAC_TIERS_SHA256=x BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID=x \
    BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET=x BRINED_ALMANAC_BUGSINK_DSN=x BRINED_ALMANAC_BUGSINK_API_TOKEN=x \
    docker compose -f compose.go.throwaway.yaml -p drill config --format json | jq -r '.services.almanac.extra_hosts[]?')"
check "go throwaway: has every service Go prod has" "$(services compose.go.prod.yaml)" "$(services compose.go.throwaway.yaml)"
check "go throwaway: the service list was read" "almanac backup db" "$(services compose.go.prod.yaml)"

# scripts/go-prod fills in the placeholders, and creates no container that would hold them.
: >"$tmp/docker-refused.log"
for c in up create run watch scale; do
  check "go-prod $c: refused" 2 "$(PATH="$tmp/bin:$PATH" scripts/go-prod "$c" >/dev/null 2>&1; echo $?)"
done
# A flag before the command is compose's own, and its last -p would win.
for c in '-p brined-almanac-prod stop' '--project-name=brined-almanac-prod stop' '-f compose.prod.yaml stop' '-- stop' ''; do
  # shellcheck disable=SC2086
  check "go-prod [$c]: refused" 2 "$(PATH="$tmp/bin:$PATH" scripts/go-prod $c >/dev/null 2>&1; echo $?)"
done
check "go-prod: a refusal calls no docker" "0" "$(wc -l <"$tmp/docker-refused.log" | tr -d ' ')"
# It starts no almanac that files for real while Go is not the live stack. The fake docker has one Go
# almanac, whose settings are in $tmp/go-runs, and lets a start through to the log.
mkdir -p "$tmp/fake"
cat >"$tmp/fake/docker" <<FAKE
#!/bin/sh
case "\$*" in
  "ps -q -a "*project=brined-almanac-go-prod*) [ ! -e "$tmp/ps-fails" ] || exit 1; [ ! -e "$tmp/go-runs" ] || echo go123 ;;
  "inspect "*" go123") ! grep -q live "$tmp/go-runs" || echo xx ;;
  *) echo "docker \$*" >>"$tmp/started" ;;
esac
FAKE
chmod +x "$tmp/fake/docker"
# go_start COMMAND LIVE-STACK RUNS: prints the exit code and how many commands reached compose.
go_start() {
  local rc=0
  rm -f "$tmp/started" "$tmp/state/live-stack" "$tmp/go-runs"
  [ -z "$2" ] || echo "$2" >"$tmp/state/live-stack"
  [ -z "$3" ] || echo "$3" >"$tmp/go-runs"
  # shellcheck disable=SC2086
  PATH="$tmp/fake:$PATH" BRINED_ALMANAC_STATE="$tmp/state" scripts/go-prod $1 >/dev/null 2>&1 || rc=$?
  echo "$rc $([ ! -e "$tmp/started" ] || wc -l <"$tmp/started" | tr -d ' ')"
}
for c in start 'start almanac' 'restart almanac' unpause; do
  for live in '' 'rust 20261228t010203z' 'switching-to-rust 20261228t010203z'; do
    check "go-prod $c, a live almanac, live-stack [$live]: refused" "1 " "$(go_start "$c" "$live" live)"
    check "go-prod $c, a read-only almanac, live-stack [$live]: goes on" "0 1" "$(go_start "$c" "$live" read-only)"
  done
  check "go-prod $c, a live almanac, and go is live: goes on" "0 1" "$(go_start "$c" 'go 20261228t010203z' live)"
done
check "go-prod stop, a live almanac beside a live Rust: goes on" "0 1" "$(go_start stop rust live)"
touch "$tmp/ps-fails"
check "go-prod start when docker cannot say: refused" "1 " "$(go_start start rust live)"

# An env file that compose reads by itself, as it reads .env.
printf 'COMPOSE_PROJECT_NAME=brined-almanac-prod\n' >"$tmp/dotenv"
check "go-prod: renders Go's project, whatever compose's env file says" brined-almanac-go-prod \
  "$(PATH="$tmp/bin:$PATH" COMPOSE_ENV_FILES="$tmp/dotenv" BRINED_ALMANAC_GO_STATE="$go_state" BRINED_ALMANAC_STATE="$tmp/state" scripts/go-prod config --format json | jq -r .name)"
check "go-prod: renders Go's project, whatever COMPOSE_PROJECT_NAME says" brined-almanac-go-prod \
  "$(PATH="$tmp/bin:$PATH" COMPOSE_PROJECT_NAME=dev BRINED_ALMANAC_GO_STATE="$go_state" BRINED_ALMANAC_STATE="$tmp/state" scripts/go-prod config --format json | jq -r .name)"

[ "$fails" -eq 0 ] || exit 1
