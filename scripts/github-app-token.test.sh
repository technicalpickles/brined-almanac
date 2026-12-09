#!/usr/bin/env bash
set -euo pipefail

# Runs scripts/github-app-token against a throwaway RSA key and real openssl, with stub op and curl
# on a temp PATH. The curl stub records each call's argv and stdin and returns canned JSON; the
# test then checks what the minter sent: a JWT the public key verifies, narrowed to one repo, and
# nothing secret in argv.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin" "$TMP/calls"
openssl genrsa -out "$TMP/key.pem" 2048 2>/dev/null
openssl rsa -in "$TMP/key.pem" -pubout -out "$TMP/pub.pem" 2>/dev/null
CLIENT_ID=Iv1.stubclientid

cat >"$TMP/bin/op" <<STUB
#!/usr/bin/env bash
printf 'op %s\n' "\$*" >>"$TMP/op-calls"
case "\$*" in
  "read op://almanac-runner/github-app/client-id") echo "$CLIENT_ID" ;;
  "read op://almanac-runner/github-app/private-key.pem") cat "$TMP/key.pem" ;;
  *) echo "op stub: unexpected: \$*" >&2; exit 1 ;;
esac
STUB

# curl: file N of $TMP/calls/ gets the argv (one per line) and the stdin (the header). The reply is
# set per case: INSTALL_CODE for the installation lookup, TOKEN_CODE for the token mint.
cat >"$TMP/bin/curl" <<STUB
#!/usr/bin/env bash
n=\$(( \$(ls "$TMP/calls" | wc -l) / 2 + 1 ))
printf '%s\n' "\$@" >"$TMP/calls/\$n.argv"
cat >"$TMP/calls/\$n.stdin"
case "\$*" in
  *"/users/technicalpickles/installation")
    code=\${INSTALL_CODE:-200}
    if [ "\$code" = 200 ]; then body='{"id":4242}'; else body='{"message":"Not Found"}'; fi ;;
  *"/app/installations/4242/access_tokens")
    code=\${TOKEN_CODE:-201}
    if [ "\$code" = 201 ]; then body='{"token":"ghs_stubtoken","expires_at":"2026-12-07T13:00:00Z"}'; else body='{"message":"Bad credentials"}'; fi ;;
  *) body='{"message":"stub: unexpected url"}'; code=500 ;;
esac
printf '%s\n%s' "\$body" "\$code"
STUB
chmod +x "$TMP/bin"/*
export PATH="$TMP/bin:$PATH"

fails=0
check() {
  local name=$1 want=$2 got=$3
  if [ "$want" = "$got" ]; then
    echo "ok   $name"
  else
    echo "FAIL $name: want [$want] got [$got]"
    fails=$((fails + 1))
  fi
}

reset() {
  rm -rf "$TMP/calls" "$TMP/op-calls"
  mkdir -p "$TMP/calls"
  unset INSTALL_CODE TOKEN_CODE
}

run_minter() {
  rc=0
  "$here/github-app-token" "$@" >"$TMP/stdout" 2>"$TMP/stderr" || rc=$?
}

curl_calls() { find "$TMP/calls" -name "*.argv" | wc -l | tr -d " "; }
op_calls() { if [ -e "$TMP/op-calls" ]; then wc -l <"$TMP/op-calls" | tr -d ' '; else echo 0; fi; }

# The JWT a call carried, from its stdin header.
jwt_of() { sed -n 's/^Authorization: Bearer //p' "$TMP/calls/$1.stdin"; }
b64url_decode() {
  local s
  s=$(tr '_-' '/+')
  while [ $((${#s} % 4)) -ne 0 ]; do s+='='; done
  printf '%s' "$s" | openssl base64 -d -A
}
# jwt_verifies <jwt>: the signature is valid for the public key.
jwt_verifies() {
  local jwt=$1 h c s
  IFS=. read -r h c s <<<"$jwt"
  printf '%s' "$s" | b64url_decode >"$TMP/sig"
  printf '%s.%s' "$h" "$c" | openssl dgst -sha256 -verify "$TMP/pub.pem" -signature "$TMP/sig" >/dev/null 2>&1 \
    && echo valid || echo invalid
}
jwt_claims() { cut -d. -f2 <<<"$1" | b64url_decode; }

reset
run_minter brineworks
check "happy: prints exactly the token" "0 ghs_stubtoken" "$rc $(cat "$TMP/stdout")"
check "happy: nothing on stderr" "" "$(cat "$TMP/stderr")"
check "happy: two calls, installation lookup then mint" "2 GET POST" \
  "$(curl_calls) $(grep -q 'users/technicalpickles/installation' "$TMP/calls/1.argv" && echo GET) $(grep -qx -- '-X' "$TMP/calls/2.argv" && grep -qx POST "$TMP/calls/2.argv" && echo POST)"

jwt=$(jwt_of 1)
check "jwt: signature verifies with the public key" "valid" "$(jwt_verifies "$jwt")"
check "jwt: header is RS256" "RS256" "$(cut -d. -f1 <<<"$jwt" | b64url_decode | jq -r .alg)"
claims=$(jwt_claims "$jwt")
check "jwt: lives 10 minutes, iss is the client id" "600 $CLIENT_ID" \
  "$(jq -r '"\(.exp - .iat) \(.iss)"' <<<"$claims")"
skew=$(jq -r --argjson now "$(date +%s)" '$now - .iat' <<<"$claims")
check "jwt: iat is backdated about a minute" "yes" "$([ "$skew" -ge 58 ] && [ "$skew" -le 65 ] && echo yes || echo "no ($skew)")"
check "jwt: both calls use a valid one" "valid" "$(jwt_verifies "$(jwt_of 2)")"

post_body=$(grep -A1 -x -- '-d' "$TMP/calls/2.argv" | tail -1)
check "mint body: one repo, four permissions" \
  '{"repositories":["brineworks"],"permissions":{"issues":"write","contents":"read","pull_requests":"read","metadata":"read"}}' \
  "$(jq -c . <<<"$post_body")"
check "mint url: the installation looked up" "yes" \
  "$(grep -q 'api.github.com/app/installations/4242/access_tokens$' "$TMP/calls/2.argv" && echo yes || echo no)"

secrets=0
sig_part=$(cut -d. -f3 <<<"$jwt")
for f in "$TMP"/calls/*.argv "$TMP/op-calls" "$TMP/stdout" "$TMP/stderr"; do
  if grep -qF -e "$sig_part" "$f" || grep -q 'PRIVATE KEY' "$f"; then secrets=$((secrets + 1)); fi
done
check "secrets: no JWT or key in any argv, stdout or stderr" "0" "$secrets"
check "secrets: the bearer header came in on stdin" "2" "$(grep -c '^Authorization: Bearer ' "$TMP"/calls/*.stdin | grep -c ':1$')"

reset
export INSTALL_CODE=404
run_minter brineworks
check "installation 404: fails, no stdout, no mint" "1 0 1" "$rc $(wc -c <"$TMP/stdout" | tr -d ' ') $(curl_calls)"
check "installation 404: names the step" "1" "$(grep -c 'installation' "$TMP/stderr" || true)"

reset
export INSTALL_CODE=401
run_minter brineworks
check "installation 401: mentions the clock" "1 1" "$rc $(grep -c 'clock' "$TMP/stderr" || true)"

reset
export TOKEN_CODE=401
run_minter brineworks
check "mint 401: fails, no stdout, mentions the clock" "1 0 1" \
  "$rc $(wc -c <"$TMP/stdout" | tr -d ' ') $(grep -c 'clock' "$TMP/stderr" || true)"

reset
export TOKEN_CODE=403
run_minter brineworks
check "mint 403: fails without the clock hint" "1 0" "$rc $(grep -c 'clock' "$TMP/stderr" || true)"

for bad in 'a b' '../x' 'x/y' '' 'repo;rm' $'a\nb'; do
  reset
  run_minter "$bad"
  check "bad repo [$bad]: refused before op or curl" "1 0 0 0" "$rc $(op_calls) $(curl_calls) $(wc -c <"$TMP/stdout" | tr -d ' ')"
done

reset
run_minter
check "no repo: refused" "1 0" "$rc $(op_calls)"

reset
run_minter a b
check "two args: refused" "1 0" "$rc $(op_calls)"

reset
run_minter pickleclaw.git_x-1
check "repo with . _ -: accepted" "0" "$rc"

[ "$fails" -eq 0 ] || exit 1
