#!/usr/bin/env bash
set -euo pipefail

# The firewall half of scripts/runner-vm-bootstrap, against a stub orb. Root's script runs here with
# its /etc and /usr/share moved under a temporary directory and stubs for what changes a system.
# Only --verify on the real VM shows that the rules refuse anything.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
conf=$here/../runner/nftables.conf
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fs=$TMP/fs
mkdir -p "$TMP/bin" "$TMP/vm" "$TMP/net" "$TMP/home/.claude/plugins" \
  "$fs/etc/apt/sources.list.d" "$fs/usr/share/keyrings" "$fs/etc/sudoers.d"
echo '{"m":{"source":{"repo":"o/m"}}}' >"$TMP/home/.claude/plugins/known_marketplaces.json"

cat >"$TMP/bin/orb" <<STUB
#!/usr/bin/env bash
case "\$*" in
  "list --format json") echo '[{"name":"almanac-runner","state":"running"},{"name":"other","state":"running"}]' ;;
  list) echo "almanac-runner running" ;;
  "info other "*) echo '{"ip4":"203.0.113.9"}' ;;
  info*) cat "$TMP/info" ;;
  *" ss "*) echo LISTEN ;;
  *"-u root bash"*)
    echo root >>"$TMP/calls"
    sed -E 's#/(etc|usr/share|usr/local/lib)/#$fs&#g' >"$TMP/root.sh"
    PATH="$TMP/vm:\$PATH" exec bash "$TMP/root.sh" "\${@:8}" ;;
  *"-u runner bash"*)
    echo runner >>"$TMP/calls"
    cat >"$TMP/step"
    if grep -q 'blocked()' "$TMP/step"; then exit "\$(cat "$TMP/network-rc")"; fi ;;
esac
STUB
printf '#!/usr/bin/env bash\necho %s\n' "'[{\"id\":\"pstack@m\",\"enabled\":true}]'" >"$TMP/bin/claude"
# A port opened in the VM is served on the Mac only when a case says so. GitHub always answers, unless
# curl itself is broken.
cat >"$TMP/bin/curl" <<STUB
#!/usr/bin/env bash
[ ! -e "$TMP/curl-broken" ] || exit 2
case "\$*" in *api.github.com*) ;; *) [ -e "$TMP/served" ] ;; esac
STUB

# What root's script calls in the VM.
stub() { { echo '#!/usr/bin/env bash'; cat; } >"$TMP/vm/$1"; }
stub id </dev/null
stub gpg <<<'cat >/dev/null'
stub loginctl <<<'echo yes'
stub stat <<'STUB'
case "${@: -1}" in */nftables.conf) echo root 644 ;; */sudoers.d/*) echo root 440 ;; *) echo root 755 ;; esac
STUB
stub dpkg <<<'echo arm64'
stub curl <<<"echo fetch >>'$TMP/calls'"
stub dpkg-query <<<"[ -e '$TMP/installed' ] && [ \"\${@: -1}\" != gh ] && echo 'install ok installed'"
stub apt-get <<<"echo \"apt-get \$*\" >>'$TMP/calls'; case \" \$* \" in *' nftables '*) touch '$TMP/installed' ;; esac"
stub nft <<STUB
[ -e "$TMP/installed" ] || exit 127
case "\$1" in
  -c) [ ! -e "$TMP/bad-rules" ] ;;
  list) [ ! -e "$TMP/loaded" ] || cat "$TMP/loaded" ;;
  *) echo "nft \$*" >>"$TMP/calls" ;;
esac
STUB
# What the VM's file loads in an empty namespace, or nft's error when it doesn't load.
stub unshare <<STUB
[ ! -e "$TMP/wont-load" ] || { echo "nft: cgroupv2 path fails"; exit 1; }
cat "$fs/etc/nftables.conf"
STUB
stub visudo </dev/null
stub systemctl <<STUB
case "\$*" in
  "enable --quiet nftables.service") touch "$TMP/enabled" ;;
  "is-enabled --quiet nftables.service") [ -e "$TMP/enabled" ] ;;
  "reload-or-restart nftables.service") cp "$fs/etc/nftables.conf" "$TMP/loaded"; echo load >>"$TMP/calls" ;;
  *) echo "systemctl \$*" >>"$TMP/calls" ;;
esac
STUB
# shellcheck disable=SC2016 # it expands in the stub
printf '#!/usr/bin/env bash\ncat "%s/answer" >&2\nexit "$(cat "%s/answer-rc")"\n' "$TMP" "$TMP" >"$TMP/net/timeout"
printf '#!/usr/bin/env bash\n' >"$TMP/net/curl"
cat >"$TMP/net/sudo" <<STUB
#!/usr/bin/env bash
echo "\$*" >"$TMP/sudo-args"
cat "$TMP/gate"
exit "\$(cat "$TMP/gate-rc")"
STUB
chmod +x "$TMP/bin/"* "$TMP/vm/"* "$TMP/net/"*

mounts=$(printf '%s\n' "$TMP/home/.claude/projects" "$TMP/state/transcripts" "$TMP/home/.local/state/brined-almanac/almanac-work" \
  | jq -R '{source: ., destination: .}' | jq -sc .)
printf '{"ip4":"203.0.113.8","record":{"config":{"isolated":true,"mounts":%s}}}' "$mounts" >"$TMP/info"
echo 0 >"$TMP/network-rc"

fails=0
check() {
  if [ "$2" = "$3" ]; then echo "ok   $1"; else
    echo "FAIL $1: want [$2] got [$3]"
    fails=$((fails + 1))
  fi
}
run() {
  : >"$TMP/calls"
  rc=0
  HOME=$TMP/home BRINED_ALMANAC_STATE=$TMP/state PATH="$TMP/bin:$PATH" \
    "$here/runner-vm-bootstrap" "$@" </dev/null >"$TMP/out" 2>&1 || rc=$?
}
yes_no() { if "$@" >/dev/null 2>&1; then echo yes; else echo no; fi; }
# What happened in the VM, in order, with repeats folded.
calls() { uniq "$TMP/calls" | sed 's/^\(apt-get [a-z]*\).*/\1/' | tr '\n' ' ' | sed 's/ $//'; }

run
check "a new VM: the bootstrap finishes" 0 "$rc"
check "a new VM: boots with this checkout's rules" yes "$(yes_no cmp "$conf" "$fs/etc/nftables.conf")"
check "a new VM: this checkout's rules are loaded" yes "$(yes_no cmp "$conf" "$TMP/loaded")"
check "a new VM: the firewall starts at boot" yes "$(yes_no test -e "$TMP/enabled")"
check "a new VM: the firewall loads after root's last download and before anything runs as the runner" \
  "apt-get install load runner" "$(calls | grep -o 'apt-get install load runner$' || calls)"

run
check "again: the same rules, swapped in by one reload" "0 yes root load runner" "$rc $(yes_no cmp "$conf" "$TMP/loaded") $(calls)"

echo "older rules" | tee "$fs/etc/nftables.conf" >"$TMP/loaded"
touch "$TMP/bad-rules"
run
check "rules nft refuses: stops before the runner's half, old rules still loaded and kept for the next boot" \
  "1 root older rules older rules" "$((rc != 0)) $(calls) $(cat "$TMP/loaded") $(cat "$fs/etc/nftables.conf")"
rm "$TMP/bad-rules"
run

gate=$fs/usr/local/lib/farmhand/firewall-loaded
check "the tick's firewall check, and the runner's leave to ask it, are this checkout's" "yes yes" \
  "$(yes_no cmp "$here/../runner/firewall-loaded" "$gate") $(yes_no cmp "$here/../runner/sudoers" "$fs/etc/sudoers.d/farmhand-firewall")"

run --verify
check "--verify: passes on what the bootstrap set up" "0 yes " \
  "$rc $(yes_no grep -qx 'firewall: ok' "$TMP/out") $(grep FAIL "$TMP/out" || true)"
cp "$TMP/step" "$TMP/network.orig"

# fails_on <name> <line>: --verify prints the line and exits 1
fails_on() {
  run --verify
  check "--verify fails on $1" "1 yes" "$rc $(yes_no grep -qF "$2" "$TMP/out")"
}
echo "# edited" >>"$fs/etc/nftables.conf"
fails_on "rules that aren't this checkout's" "installed $fs/etc/nftables.conf: FAIL"
cp "$conf" "$fs/etc/nftables.conf"
mv "$TMP/loaded" "$TMP/unloaded"
fails_on "rules that aren't loaded" "firewall: FAIL not loaded"
echo "older rules, policy drop" >"$TMP/loaded"
fails_on "older rules still loaded" "firewall: FAIL what's loaded isn't what /etc/nftables.conf says"
mv "$TMP/unloaded" "$TMP/loaded"
touch "$TMP/wont-load"
fails_on "a file that won't load at the next boot" "firewall: FAIL /etc/nftables.conf doesn't load: nft: cgroupv2 path fails"
rm "$TMP/wont-load"
rm "$TMP/enabled"
fails_on "a firewall that won't start at boot" "firewall at boot: FAIL"
touch "$TMP/enabled" "$TMP/served"
fails_on "a port in the VM served on the Mac" "no port served on the Mac: FAIL"
rm "$TMP/served"
touch "$TMP/curl-broken"
fails_on "a broken curl on the Mac" "no port served on the Mac: FAIL curl"
rm "$TMP/curl-broken"
echo 1 >"$TMP/network-rc"
fails_on "network checks that don't finish" "network checks: FAIL did not finish"

# The network checks themselves, on a stub for the connection. Four private addresses: the Mac's two
# names, one of its addresses, and another VM's.
sed "s#PATH=/usr/bin:/bin#PATH=$TMP/net:/usr/bin:/bin#" "$TMP/network.orig" >"$TMP/network.sh"
# answers <exit code> <message> <wanted text> [other VM]: how many lines have the text
answers() {
  echo "$1" >"$TMP/answer-rc"
  echo "$2" >"$TMP/answer"
  bash "$TMP/network.sh" 203.0.113.7 "${4-203.0.113.9}" 2>&1 | grep '^no network to' | grep -c "$3" || true
}
check "network: a refused private address passes" 4 "$(answers 1 "bash: connect: No route to host" ': ok$')"
check "network: one that connects fails" 4 "$(answers 0 "" ': FAIL connected')"
check "network: one that answers for itself fails" 4 "$(answers 1 "bash: connect: Connection refused" ': FAIL')"
check "network: one that times out fails" 4 "$(answers 124 "" ': FAIL no answer')"
check "network: no other VM to try fails" 1 "$(answers 1 "bash: connect: No route to host" 'other VMs: FAIL' "")"

# The tick's own question, asked as the runner.
echo "not loaded" >"$TMP/gate"
for rc in 0 1; do
  echo "$rc" >"$TMP/gate-rc"
  case $rc in 0) want="farmhand's firewall check: ok" ;; *) want="farmhand's firewall check: FAIL not loaded" ;; esac
  check "network: the tick's firewall check exits $rc" "$want -n /usr/local/lib/farmhand/firewall-loaded" \
    "$(bash "$TMP/network.sh" 203.0.113.7 203.0.113.9 2>&1 | grep '^farmhand') $(cat "$TMP/sudo-args" 2>/dev/null)"
done

# Two files, one set of rules: only comments and the table's name may differ.
rules() { sed -e 's/^ *#.*//' -e "s/^table inet $2 {/table inet VM {/" "$1" | grep -v '^$'; }
check "the same rules as mill-runner's" "$(rules "$here/../mill/vm/nftables.conf" mill)" "$(rules "$conf" runner)"

mkdir -p "${gate%/*}"
echo "exit 0" >"$gate"
fails_on "a firewall check that isn't this checkout's" "installed $gate: FAIL"

[ "$fails" -eq 0 ] || exit 1
