#!/usr/bin/env bash
set -euo pipefail

# Runs scripts/install-almanac-work --systemd --print and checks the rendered units. Portable: it
# never installs anything, so it needs neither systemd nor launchd.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/home"
export HOME=$TMP/home

# The installer schedules the main checkout, not the worktree it runs from.
checkout=$(git -C "$here" worktree list --porcelain | sed -n '1s/^worktree //p')

fail=0
check() {
  local desc=$1
  shift
  if "$@"; then
    echo "ok   $desc"
  else
    echo "FAIL $desc"
    fail=1
  fi
}

"$here/install-almanac-work" --systemd --print >"$TMP/out"

# Split on "# --- <filename>" header lines into one file per unit.
mkdir -p "$TMP/units"
awk -v dir="$TMP/units" '/^# --- /{ out = dir "/" $3; next } out { print > out }' "$TMP/out"

units=("$TMP"/units/*)
# shellcheck disable=SC2317  # these run indirectly through check
has() { grep -qxF -- "$2" "$TMP/units/$1"; }
# shellcheck disable=SC2317
lacks() { ! grep -q -- "$2" "$TMP/units/$1"; }
# shellcheck disable=SC2317
exec_has_no_assignment() { ! sed -n 's/^ExecStart=//p' "$TMP/units/$1" | grep -q '='; }

check "renders four units" test "${#units[@]}" -eq 4

check "brineworks timer: even hours" has almanac-work-brineworks.timer 'OnCalendar=*-*-* 00/2:17:00'
check "brineworks timer: Persistent=false" has almanac-work-brineworks.timer 'Persistent=false'
check "pickleclaw timer: odd hours" has almanac-work-pickleclaw.timer 'OnCalendar=*-*-* 01/2:17:00'
check "pickleclaw timer: Persistent=false" has almanac-work-pickleclaw.timer 'Persistent=false'

for repo in brineworks pickleclaw; do
  svc=almanac-work-$repo.service
  check "$repo service: Type=oneshot" has "$svc" 'Type=oneshot'
  check "$repo service: TimeoutStartSec=55min" has "$svc" 'TimeoutStartSec=55min'
  check "$repo service: WorkingDirectory" has "$svc" "WorkingDirectory=$checkout"
  check "$repo service: ExecStart" has "$svc" "ExecStart=$checkout/scripts/almanac-work-run --when-idle $repo"
  check "$repo service: no StandardOutput" lacks "$svc" '^StandardOutput='
  check "$repo service: no EnvironmentFile" lacks "$svc" '^EnvironmentFile='
  check "$repo service: no Environment" lacks "$svc" '^Environment='
  check "$repo service: no assignment in ExecStart" exec_has_no_assignment "$svc"
  check "$repo timer: Unit points at the service" has "almanac-work-$repo.timer" "Unit=$svc"
  check "$repo timer: WantedBy=timers.target" has "almanac-work-$repo.timer" 'WantedBy=timers.target'
done

if command -v systemd-analyze >/dev/null 2>&1; then
  # verify checks ExecStart against the real filesystem; the main checkout holds the wrapper once merged.
  check "systemd-analyze verify" systemd-analyze verify --user "$TMP"/units/*
else
  echo "skip systemd-analyze verify (systemd-analyze not installed)"
fi

exit "$fail"
