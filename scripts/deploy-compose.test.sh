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

[ "$fails" -eq 0 ] || exit 1
