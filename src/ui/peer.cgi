#!/bin/bash
# Endpoint for other NAS with Advanced ACME (draft, see docs/peer-import.md).
#
# Reachable without a DSM sign-in, so it trusts nothing it is sent: a request
# does something only after its HMAC (pairing code) or signature (paired key)
# is verified, failures all look the same, and certificates leave this NAS
# only encrypted for the NAS that asks.

export LC_ALL=C
SELF="$(readlink -f "$0" 2>/dev/null || echo "$0")"
AACME_TARGET="${AACME_TARGET:-$(dirname "$(dirname "$SELF")")}"
if [ ! -f "${AACME_TARGET}/lib/all.sh" ]; then
  AACME_PKG="${SCRIPT_NAME#*/3rdparty/}"
  AACME_PKG="${AACME_PKG%%/*}"
  AACME_TARGET="/var/packages/${AACME_PKG:-AdvancedACME}/target"
fi

# shellcheck source=../lib/all.sh
. "${AACME_TARGET}/lib/all.sh"

answer() {
  printf 'Status: %s\r\nContent-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n' "$1"
  printf '%s' "$2"
  exit 0
}

refuse() { answer "403 Forbidden" '{"ok":false,"error":"refused"}'; }

# GET: DSM refuses POST requests to package CGIs without a DSM sign-in.
# Nothing secret travels in the query (certificates, HMAC, signature).
[ "${REQUEST_METHOD:-}" = "GET" ] || answer "405 Method Not Allowed" '{"ok":false,"error":"method_not_allowed"}'
body="${QUERY_STRING:-}"
[ -n "$body" ] && [ "${#body}" -le 16384 ] || refuse

declare -A P
IFS='&' read -r -a pairs <<<"$body"
for pair in "${pairs[@]}"; do
  key="${pair%%=*}"
  [[ "$key" =~ ^[a-z]{1,16}$ ]] || continue
  [[ "$pair" == *=* ]] && P[$key]="$(urldecode "${pair#*=}")"
done

aacme_init_dirs
[ -d "$PEER_DIR" ] || refuse

case "${P[action]:-}" in
  pair) out="$(peer_pair_request "${P[grant]:-}" "${P[name]:-}" "${P[cert]:-}" "${P[mac]:-}")" ;;
  fetch) out="$(peer_fetch_request "${P[peer]:-}" "${P[time]:-}" "${P[sig]:-}")" ;;
  *) refuse ;;
esac
[ -n "$out" ] || refuse
answer "200 OK" "$out"
