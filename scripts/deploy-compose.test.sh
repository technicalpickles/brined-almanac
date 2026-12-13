#!/usr/bin/env bash
set -euo pipefail

# compose.prod.yaml takes both image tags from BRINED_ALMANAC_TAG, and falls back to :prod when it
# is unset (every hand-typed ps, exec and logs). Renders the real file with stub values.

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Set but empty: deploy keeps no log, so these runs leave nothing in the real ~/.local/state.
export BRINED_ALMANAC_DEPLOY_LOG=

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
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
# compose file: --rollback skips the clean tree check, and a stub op that refuses the tiers.toml
# fetch stops it right after the guards, so a refusal names ALMANAC_MODE or the tasks address and a
# pass reaches the fetch. A docker shim lets only `compose ... config` through to the real docker;
# any other call is logged and fails, so the test cannot touch the stack if the stub op ever stops
# stopping the deploy first.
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
  elif [[ $err == *"could not fetch tiers.toml"* ]]; then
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

check "the docker shim refused nothing: no docker call but compose config" "0" "$(wc -l <"$tmp/docker-refused.log" | tr -d ' ')"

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

[ "$fails" -eq 0 ] || exit 1
