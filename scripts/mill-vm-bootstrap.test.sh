#!/usr/bin/env bash
set -euo pipefail

# What scripts/mill-vm-bootstrap does on the Mac, against a stub orb: how it creates the VM, and that
# it puts nothing in one with a hole in it. --verify and --drill check the VM itself.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/bin"

cat >"$TMP/bin/orb" <<STUB
#!/usr/bin/env bash
case "\$1" in
  list) cat "$TMP/list" ;;
  info) cat "$TMP/info" ;;
  create) echo "\$*" >>"$TMP/created"; echo "mill-runner running" >"$TMP/list" ;;
  -m)
    # With run-root, root's scripts run here, on the stubs in $TMP/vm.
    if [ -e "$TMP/run-root" ] && [ "\$4 \$5" = "root bash" ]; then export PATH="$TMP/vm:\$PATH"; exec bash "\${@:6}"; fi
    [ "\$5" != ss ] || { echo LISTEN; exit; }
    cat >>"$TMP/scripts"; echo "\$4" >>"$TMP/entered"; printf '%s\n' "\${@: -1}" >>"$TMP/last-args" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$TMP/bin/orb"
export PATH="$TMP/bin:$PATH"

fails=0
check() {
  if [ "$2" = "$3" ]; then echo "ok   $1"; else
    echo "FAIL $1: want [$2] got [$3]"
    fails=$((fails + 1))
  fi
}
# run <orb list> <vm config> [args...]
run() {
  rm -f "$TMP"/{created,entered,scripts,last-args}
  echo "$1" >"$TMP/list"
  printf '{"record":{"config":%s}}' "$2" >"$TMP/info"
  shift 2
  rc=0
  "$here/mill-vm-bootstrap" "$@" </dev/null >"$TMP/out" 2>&1 || rc=$?
}
entered() { if [ -e "$TMP/entered" ]; then tr '\n' ' ' <"$TMP/entered"; fi; }
good='{"isolated":true,"isolate_network":true,"forward_ssh_agent":false}'

run "" "$good"
check "no VM: creates it isolated, network too, with no mounts, then sets up root and mill" \
  "0 create --isolated --isolate-network ubuntu:noble mill-runner|root mill " "$rc $(cat "$TMP/created")|$(entered)"
run "mill-runner running" "$good"
check "VM there: creates nothing" "0 no" "$rc $([ -e "$TMP/created" ] && echo yes || echo no)"

for hole in '{"isolated":false,"isolate_network":true}' '{"isolated":true,"isolate_network":false}' \
  '{"isolated":true,"isolate_network":true,"mounts":[{"source":"/a","destination":"/a"}]}' \
  '{"isolated":true,"isolate_network":true,"forward_ssh_agent":true}'; do
  run "mill-runner running" "$hole"
  check "refuses a VM with $hole" "1 " "$rc $(entered)"
done

run "mill-runner stopped" "$good" --verify
check "--verify: a stopped VM fails" "1 vm running: FAIL" "$rc $(cat "$TMP/out")"
for args in "--try-app" "--try-app x;id" "--try-app a/b" "--nope"; do
  # shellcheck disable=SC2086 # the words are the arguments
  run "mill-runner running" "$good" $args
  check "refuses [$args]" "2 " "$rc $(entered)"
done

# The tick's unit is installed as it is in the checkout, and nothing the bootstrap sends to the VM
# enables or starts it. Only --verify, as mill, tries to start one, and must be refused.
run "mill-runner running" "$good"
unit=$here/../mill/vm/mill-tick@.service
check "installs the tick's unit, root's, 0644" "yes" \
  "$(grep -qxF "/etc/systemd/system/mill-tick@.service 644 $(base64 <"$unit" | tr -d '\n')" "$TMP/last-args" && echo yes || echo no)"
check "never enables or starts a tick" "0" "$(grep -cE 'systemctl[^|;]*(enable|start|restart)[^|;]*mill-tick' "$TMP/scripts" || true)"
check "the tick's unit has nothing to enable it by" "0" "$(grep -c '^\[Install\]' "$unit" || true)"
check "the tick's unit needs its token" "BindsTo=mill-token@%i.service After=mill-token@%i.service" \
  "$(grep -E '^(BindsTo|After)=' "$unit" | tr '\n' ' ' | sed 's/ $//')"
# Each line the tick's safety rests on, once and as written. Without User= the tick runs as root.
for want in User=mill "ExecStart=/opt/brined-almanac/scripts/mill-tick --run --repo %i" KillMode=mixed \
  TimeoutStartSec=6h5min TimeoutStopSec=2min EnvironmentFile=/etc/mill-tick/skift.env \
  Environment=CREDENTIALS_DIRECTORY=/run/mill-token/%i Environment=HOME=/ Type=oneshot \
  Environment=PATH=/usr/local/bin:/usr/bin:/bin \
  Environment=MILL_SIDECAR=/usr/local/lib/mill-sidecar/dist/main.js \
  Environment=ALMANAC_BUDGET_TRANSCRIPTS=/var/lib/mill-budget; do
  check "the tick's unit has $want" "$want" "$(awk -v key="${want%=*}=" 'index($0, key) == 1' "$unit")"
done

# --verify's root checks, run here against a stub systemctl: a tick that root started, and that
# failed or still runs, starts nothing by itself. An enabled unit does.
mkdir "$TMP/vm"
cat >"$TMP/vm/systemctl" <<STUB
#!/usr/bin/env bash
case "\$1" in
  is-enabled) cat "$TMP/enabled" ;;
  list-units) echo "mill-tick@sb.service loaded failed failed mill tick on sb" ;;
esac
STUB
chmod +x "$TMP/vm/systemctl"
touch "$TMP/run-root"
for enabled in static enabled; do
  echo "$enabled" >"$TMP/enabled"
  run "mill-runner running" "$good" --verify
  case $enabled in static) want="no tick starts by itself: ok" ;; *) want="no tick starts by itself: FAIL mill-tick@sb.service is enabled" ;; esac
  check "--verify with a failed tick loaded and the unit $enabled" "$want" "$(grep '^no tick starts by itself' "$TMP/out")"
done

[ "$fails" -eq 0 ] || exit 1
