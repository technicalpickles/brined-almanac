#!/usr/bin/env bash
set -euo pipefail

# compose.prod.yaml takes both image tags from BRINED_ALMANAC_TAG, and falls back to :prod when it
# is unset (every hand-typed ps, exec and logs). Renders the real file with stub values.

cd "$(dirname "${BASH_SOURCE[0]}")/.."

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
# env_file dialect. Runs the real deploy against the real compose file: --rollback skips the clean
# tree check, and a stub op that refuses the tiers.toml fetch stops it right after the guard, so a
# refusal names ALMANAC_MODE and a pass reaches the fetch.
mkdir -p "$tmp/bin" "$tmp/state/transcripts"
: >"$tmp/state/known_hosts"
printf '#!/bin/sh\nexit 1\n' >"$tmp/bin/op"
chmod +x "$tmp/bin/op"
mode_guard() {
  { printf '%b' "$1"; echo 'SKIFT_ADDRESS=http://skift.invalid'; } >"$tmp/state/prod.env"
  local err
  err=$(env -u BRINED_ALMANAC_TAG -u COMPOSE_PROJECT_NAME PATH="$tmp/bin:$PATH" BRINED_ALMANAC_STATE="$tmp/state" BRINED_ALMANAC_OP_TOKEN=stub \
    scripts/deploy --rollback abc1234 2>&1 >/dev/null || true)
  if [[ $err == *ALMANAC_MODE* ]]; then
    echo refused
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

[ "$fails" -eq 0 ] || exit 1
