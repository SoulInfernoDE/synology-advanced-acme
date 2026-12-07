#!/bin/bash
# Certificates from another NAS (draft, see docs/peer-import.md).
#
# A source NAS lets paired NAS fetch selected certificates through peer.cgi.
# A receiving NAS fetches them, stores them where acme.sh keeps its own (never
# renewed by acme.sh) and installs them in its DSM like an own certificate.
# Every certificate travels signed by the source and encrypted for the
# receiver (CMS); HTTPS is used but not relied upon.

PEER_DIR="${AACME_VAR}/peer"
PEER_KEY="${PEER_DIR}/id.key"
PEER_CRT="${PEER_DIR}/id.crt"
PEER_GRANTS="${PEER_DIR}/grants"   # source: open pairing codes
PEER_CLIENTS="${PEER_DIR}/clients" # source: NAS that may fetch
PEER_SOURCES="${PEER_DIR}/sources" # receiver: NAS to fetch from
PEER_CODE_TTL="${AACME_PEER_CODE_TTL:-1800}"
PEER_CODE_TRIES=5
PEER_CLOCK_SKEW=300
# acme.sh renews when Le_NextRenewTime has passed: never for taken-over ones.
PEER_NO_RENEW=4102444800
PEER_WEBROOT=aacme_peer
# Code alphabet without 0/O and 1/I: 32 characters, 5 bits each (80 bits).
PEER_CODE_CHARS='ABCDEFGHJKLMNPQRSTUVWXYZ23456789'

peer_hostname() {
  local h
  h="$(hostname 2>/dev/null)"
  h="${h//[^A-Za-z0-9.-]/}"
  printf '%s' "${h:0:63}"
}

peer_init() {
  mkdir -p "$PEER_GRANTS" "$PEER_CLIENTS" "$PEER_SOURCES" "${PEER_DIR}/tmp" || return 1
  chmod 700 "$PEER_DIR"
  [ -s "$PEER_KEY" ] && [ -s "$PEER_CRT" ] && return 0
  # 10 years: 32-bit systems cannot express dates after 2038.
  (umask 077 && openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=Advanced ACME $(peer_hostname)" \
    -keyout "${PEER_KEY}.tmp" -out "${PEER_CRT}.tmp" >/dev/null 2>&1) || return 1
  mv -f "${PEER_KEY}.tmp" "$PEER_KEY" && mv -f "${PEER_CRT}.tmp" "$PEER_CRT"
}

# peer_id CERT_FILE: 16 hex characters of the SHA-256 of the certificate.
peer_id() {
  openssl x509 -in "$1" -outform DER 2>/dev/null | sha256sum | cut -c1-16
}

valid_peer_id() { [[ "$1" =~ ^[0-9a-f]{16}$ ]]; }

# peer_tmp: private scratch directory, removed by the caller.
peer_tmp() { mktemp -d "${PEER_DIR}/tmp/x.XXXXXX"; }

# peer_hmac KEY: HMAC-SHA256 of stdin. The key goes through the environment,
# never on a command line (visible to other processes).
# DSM 6 has Python 2.7 only, so the code works with both.
peer_hmac() {
  local py
  py="$(command -v python3 2>/dev/null || command -v python 2>/dev/null)"
  AACME_HMAC_KEY="$1" "$py" -E -s -c 'import hashlib, hmac, os, sys
data = getattr(sys.stdin, "buffer", sys.stdin).read()
print(hmac.new(os.environ["AACME_HMAC_KEY"].encode(), data, hashlib.sha256).hexdigest())'
}

peer_code_norm() {
  local c="${1^^}"
  printf '%s' "${c//[^A-Z0-9]/}"
}

peer_grant_id() { printf '%s' "$1" | sha256sum | cut -c1-16; }

peer_clean_name() {
  local n="${1//[^A-Za-z0-9 ._-]/}"
  printf '%s' "${n:0:63}"
}

# peer_own_cert ID: a certificate this NAS obtains itself (may be shared).
peer_own_cert() {
  cert_exists "$1" && [ "$(acme_conf_get "${ACME_CFG}/$1/${1%_ecc}.conf" Le_Webroot)" != "$PEER_WEBROOT" ]
}

# peer_names CERT_FILE: DNS names of a certificate, one per line.
peer_names() {
  # "-ext subjectAltName" needs OpenSSL 1.1.1; DSM 6 ships 1.0.2.
  openssl x509 -noout -text -in "$1" 2>/dev/null | sed -n '/Subject Alternative Name/{n;p;}' | tr ',' '\n' |
    sed -n 's/^ *DNS://p' | tr -d ' '
}

# --- Source NAS ----------------------------------------------------------------

# cmd_peer_grant CERT_ID...: a one-time pairing code for these certificates.
cmd_peer_grant() {
  local id ids=() code="" gid now list
  for id in "$@"; do
    [ -n "$id" ] || continue
    peer_own_cert "$id" || { printf '{"ok":false,"error":"peer_cert_invalid"}'; return 0; }
    ids+=("$id")
  done
  [ "${#ids[@]}" -gt 0 ] || { printf '{"ok":false,"error":"peer_no_certs"}'; return 0; }
  peer_init || { printf '{"ok":false,"error":"peer_init"}'; return 0; }
  while [ "${#code}" -lt 16 ]; do
    code+="$(head -c 64 /dev/urandom | LC_ALL=C tr -dc "$PEER_CODE_CHARS" | head -c $((16 - ${#code})))"
  done
  gid="$(peer_grant_id "$code")"
  now="$(date +%s)"
  list="$(IFS=,; printf '%s' "${ids[*]}")"
  (umask 077 && printf 'code=%s\nexpires=%s\ntries=0\ncerts=%s\n' "$code" "$((now + PEER_CODE_TTL))" "$list" \
    >"${PEER_GRANTS}/${gid}.conf")
  activity_log peer_code_created certs "$list"
  printf '{"ok":true,"code":%s,"expires":%s,"urls":%s}' \
    "$(json_str "${code:0:4}-${code:4:4}-${code:8:4}-${code:12:4}")" "$((now + PEER_CODE_TTL))" "$(peer_own_urls)"
}

# peer_own_urls: addresses of this NAS the other NAS can enter (JSON list).
peer_own_urls() {
  local port ip h out="["
  port="$(dsm_ports https 2>/dev/null | head -n1)"
  [[ "$port" =~ ^[0-9]+$ ]] || port=5001
  ip="$("$(command -v ip 2>/dev/null || echo /sbin/ip)" -4 -o addr show scope global 2>/dev/null |
    awk '{print $4}' | cut -d/ -f1 | head -n1)"
  h="$(peer_hostname)"
  [ -n "$ip" ] && out+="$(json_str "https://${ip}:${port}"),"
  [ -n "$h" ] && out+="$(json_str "https://${h}.local:${port}"),"
  printf '%s]' "${out%,}"
}

# peer_pair_request GRANT NAME CERT_B64 MAC (peer.cgi "pair"). MAC is
# HMAC(code, "pair1|" CERT_B64). The answer carries this NAS's certificate,
# the agreed certificate ids and HMAC(code, "pair2|" OWN_CERT_B64 "|"
# CERT_B64 "|" IDS), so the receiver knows it reached the NAS that showed the
# code and which certificates it may take over. Any failure: return 1.
peer_pair_request() {
  local gid="$1" name cert_b64="$3" mac="$4" f code expires tries certs tmp cid mine
  name="$(peer_clean_name "$2")"
  [[ "$gid" =~ ^[0-9a-f]{16}$ ]] && [[ "$mac" =~ ^[0-9a-f]{64}$ ]] || return 1
  [[ "$cert_b64" =~ ^[A-Za-z0-9+/=]{100,8000}$ ]] || return 1
  f="${PEER_GRANTS}/${gid}.conf"
  [ -f "$f" ] || return 1
  code="$(kv_get "$f" code)"
  expires="$(kv_get "$f" expires 0)"
  tries="$(kv_get "$f" tries 0)"
  certs="$(kv_get "$f" certs)"
  if [ "$(date +%s)" -gt "$expires" ] || [ "$tries" -ge "$PEER_CODE_TRIES" ]; then
    rm -f "$f"
    return 1
  fi
  if [ "$(printf 'pair1|%s' "$cert_b64" | peer_hmac "$code")" != "$mac" ]; then
    tries=$((tries + 1))
    if [ "$tries" -ge "$PEER_CODE_TRIES" ]; then
      rm -f "$f"
      activity_log peer_code_blocked
    else
      kv_set "$f" tries "$tries"
    fi
    return 1
  fi
  tmp="$(peer_tmp)" || return 1
  if ! printf '%s' "$cert_b64" | base64 -d >"${tmp}/cert.pem" 2>/dev/null ||
    ! openssl x509 -noout -in "${tmp}/cert.pem" 2>/dev/null; then
    rm -rf "$tmp"
    return 1
  fi
  rm -f "$f"
  cid="$(peer_id "${tmp}/cert.pem")"
  mkdir -p "${PEER_CLIENTS}/${cid}"
  mv -f "${tmp}/cert.pem" "${PEER_CLIENTS}/${cid}/cert.pem"
  rm -rf "$tmp"
  rm -f "${PEER_CLIENTS}/${cid}/client.conf"
  kv_set "${PEER_CLIENTS}/${cid}/client.conf" name "${name:-NAS}"
  kv_set "${PEER_CLIENTS}/${cid}/client.conf" certs "$certs"
  kv_set "${PEER_CLIENTS}/${cid}/client.conf" paired "$(date +%s)"
  activity_log peer_client_paired name "${name:-NAS}"
  mine="$(base64 <"$PEER_CRT" | tr -d '\n')"
  printf '{"ok":true,"name":%s,"cert":%s,"certs":%s,"mac":%s}' "$(json_str "$(peer_hostname)")" "$(json_str "$mine")" \
    "$(json_str "$certs")" "$(json_str "$(printf 'pair2|%s|%s|%s' "$mine" "$cert_b64" "$certs" | peer_hmac "$code")")"
}

# peer_fetch_request PEER TIME SIG_B64 (peer.cgi "fetch"): the signature of
# "fetch1|PEER|TIME" with the paired key proves who asks. The answer holds
# one CMS message per allowed certificate: signed by this NAS, then encrypted
# for the asking NAS.
peer_fetch_request() {
  local cid="$1" when="$2" sig="$3" dir tmp id domain d now first=1 items="" cms
  valid_peer_id "$cid" && [[ "$when" =~ ^[0-9]{1,12}$ ]] && [[ "$sig" =~ ^[A-Za-z0-9+/=]{100,2000}$ ]] || return 1
  dir="${PEER_CLIENTS}/${cid}"
  [ -f "${dir}/cert.pem" ] || return 1
  now="$(date +%s)"
  [ "$when" -le $((now + PEER_CLOCK_SKEW)) ] && [ "$when" -ge $((now - PEER_CLOCK_SKEW)) ] || return 1
  tmp="$(peer_tmp)" || return 1
  printf '%s' "$sig" | base64 -d >"${tmp}/sig" 2>/dev/null
  openssl x509 -noout -pubkey -in "${dir}/cert.pem" >"${tmp}/pub.pem" 2>/dev/null
  if ! printf 'fetch1|%s|%s' "$cid" "$when" |
    openssl dgst -sha256 -verify "${tmp}/pub.pem" -signature "${tmp}/sig" >/dev/null 2>&1; then
    rm -rf "$tmp"
    return 1
  fi
  for id in $(kv_get "${dir}/client.conf" certs | tr ',' ' '); do
    peer_own_cert "$id" || continue
    domain="${id%_ecc}"
    d="${ACME_CFG}/${id}"
    [ -s "${d}/${domain}.cer" ] && [ -s "${d}/${domain}.key" ] || continue
    {
      printf 'format=aacme-peer-1\npeer=%s\ntime=%s\nid=%s\n' "$cid" "$now" "$id"
      printf 'key_b64=%s\n' "$(base64 <"${d}/${domain}.key" | tr -d '\n')"
      printf 'cert_b64=%s\n' "$(base64 <"${d}/${domain}.cer" | tr -d '\n')"
      printf 'chain_b64=%s\n' "$(base64 <"${d}/ca.cer" 2>/dev/null | tr -d '\n')"
    } >"${tmp}/payload"
    cms="$(openssl cms -sign -signer "$PEER_CRT" -inkey "$PEER_KEY" -nodetach -binary -outform DER \
      -in "${tmp}/payload" 2>/dev/null | openssl cms -encrypt -aes256 -binary -outform DER "${dir}/cert.pem" \
      2>/dev/null | base64 | tr -d '\n')"
    rm -f "${tmp}/payload"
    [ -n "$cms" ] || continue
    [ "$first" = 1 ] || items+=","
    first=0
    items+="{\"id\":$(json_str "$id"),\"cms\":$(json_str "$cms")}"
  done
  rm -rf "$tmp"
  kv_set "${dir}/client.conf" last_fetch "$now"
  printf '{"ok":true,"name":%s,"items":[%s]}' "$(json_str "$(peer_hostname)")" "$items"
}

cmd_peer_client_remove() {
  valid_peer_id "$1" && [ -d "${PEER_CLIENTS}/$1" ] || { printf '{"ok":false,"error":"peer_not_found"}'; return 0; }
  activity_log peer_client_removed name "$(kv_get "${PEER_CLIENTS}/$1/client.conf" name)"
  rm -rf "${PEER_CLIENTS:?}/$1"
  printf '{"ok":true}'
}

# --- Receiving NAS ------------------------------------------------------------

# peer_post URL: send the form fields from stdin (as query: DSM refuses POST
# to package CGIs without a sign-in), print the answer. Only HTTPS; the
# certificate of the other NAS is not checked (it may be self-signed or the
# very one being replaced): what it sends is signed and encrypted.
peer_post() {
  local proto="=https"
  [ -n "${AACME_PEER_ALLOW_HTTP:-}" ] && proto="=https,http"
  curl -sS -k -G --proto "$proto" --max-time 60 --max-filesize 4000000 --data-binary @- "$1" 2>/dev/null
}

urlenc() { jq -rn --arg s "$1" '$s|@uri'; }

# peer_endpoints ADDRESS: peer.cgi URLs to try for what the user entered.
peer_endpoints() {
  local a="${1%/}"
  case "$a" in
    *.cgi) printf '%s\n' "$a" ;;
    *)
      printf '%s/webman/3rdparty/AdvancedACME/peer.cgi\n' "$a"
      printf '%s/webman/3rdparty/advanced-acme/peer.cgi\n' "$a"
      ;;
  esac
}

valid_peer_address() {
  local re='^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$'
  [ -n "${AACME_PEER_ALLOW_HTTP:-}" ] && re='^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$'
  [[ "$1" =~ $re ]]
}

# cmd_peer_pair ADDRESS CODE: pair with a source NAS.
cmd_peer_pair() {
  local addr="$1" code gid mine mac url resp tmp sid name
  code="$(peer_code_norm "$2")"
  valid_peer_address "$addr" || { printf '{"ok":false,"error":"peer_address"}'; return 0; }
  [ "${#code}" = 16 ] && [[ "$code" =~ ^[$PEER_CODE_CHARS]+$ ]] || { printf '{"ok":false,"error":"peer_code"}'; return 0; }
  peer_init || { printf '{"ok":false,"error":"peer_init"}'; return 0; }
  gid="$(peer_grant_id "$code")"
  mine="$(base64 <"$PEER_CRT" | tr -d '\n')"
  mac="$(printf 'pair1|%s' "$mine" | peer_hmac "$code")"
  while IFS= read -r url; do
    resp="$(printf 'action=pair&grant=%s&name=%s&cert=%s&mac=%s' "$gid" "$(urlenc "$(peer_hostname)")" \
      "$(urlenc "$mine")" "$mac" | peer_post "$url")"
    printf '%s' "$resp" | jq -e '.ok != null' >/dev/null 2>&1 && break
    resp=""
  done < <(peer_endpoints "$addr")
  [ -n "$resp" ] || { printf '{"ok":false,"error":"peer_unreachable"}'; return 0; }
  if [ "$(printf '%s' "$resp" | jq -r '.ok')" != true ]; then
    printf '{"ok":false,"error":"peer_pair_refused"}'
    return 0
  fi
  local theirs certs id
  theirs="$(printf '%s' "$resp" | jq -r '.cert // empty')"
  certs="$(printf '%s' "$resp" | jq -r '.certs // empty')"
  [[ "$theirs" =~ ^[A-Za-z0-9+/=]{100,8000}$ ]] || { printf '{"ok":false,"error":"peer_bad_answer"}'; return 0; }
  for id in ${certs//,/ }; do
    valid_cert_id "$id" || { printf '{"ok":false,"error":"peer_bad_answer"}'; return 0; }
  done
  if [ "$(printf 'pair2|%s|%s|%s' "$theirs" "$mine" "$certs" | peer_hmac "$code")" != "$(printf '%s' "$resp" | jq -r '.mac // empty')" ]; then
    printf '{"ok":false,"error":"peer_bad_answer"}'
    return 0
  fi
  tmp="$(peer_tmp)"
  printf '%s' "$theirs" | base64 -d >"${tmp}/cert.pem" 2>/dev/null
  if ! openssl x509 -noout -in "${tmp}/cert.pem" 2>/dev/null; then
    rm -rf "$tmp"
    printf '{"ok":false,"error":"peer_bad_answer"}'
    return 0
  fi
  sid="$(peer_id "${tmp}/cert.pem")"
  name="$(peer_clean_name "$(printf '%s' "$resp" | jq -r '.name // empty')")"
  mkdir -p "${PEER_SOURCES}/${sid}"
  mv -f "${tmp}/cert.pem" "${PEER_SOURCES}/${sid}/cert.pem"
  rm -rf "$tmp"
  rm -f "${PEER_SOURCES}/${sid}/source.conf"
  kv_set "${PEER_SOURCES}/${sid}/source.conf" name "${name:-NAS}"
  kv_set "${PEER_SOURCES}/${sid}/source.conf" url "$url"
  # Only these may ever be taken over from this source.
  kv_set "${PEER_SOURCES}/${sid}/source.conf" certs "$certs"
  kv_set "${PEER_SOURCES}/${sid}/source.conf" paired "$(date +%s)"
  activity_log peer_source_paired name "${name:-NAS}"
  printf '{"ok":true,"source":%s,"name":%s}' "$(json_str "$sid")" "$(json_str "${name:-NAS}")"
}

# peer_fetch SOURCE_ID: fetch, check and store the certificates of one source
# and install new ones in DSM. Runs as a job (log with @@ markers).
peer_fetch() {
  local sid="$1" dir conf url when sig resp tmp n i id cms rc=0 changed=()
  dir="${PEER_SOURCES}/${sid}"
  conf="${dir}/source.conf"
  [ -f "${dir}/cert.pem" ] || { echo "Unknown source."; return 1; }
  peer_init || return 1
  url="$(kv_get "$conf" url)"
  echo "Fetching from $(kv_get "$conf" name) (${url%%/webman/*}) ..."
  tmp="$(peer_tmp)" || return 1
  when="$(date +%s)"
  sig="$(printf 'fetch1|%s|%s' "$(peer_id "$PEER_CRT")" "$when" | openssl dgst -sha256 -sign "$PEER_KEY" 2>/dev/null |
    base64 | tr -d '\n')"
  resp="$(printf 'action=fetch&peer=%s&time=%s&sig=%s' "$(peer_id "$PEER_CRT")" "$when" "$(urlenc "$sig")" |
    peer_post "$url")"
  kv_set "$conf" last_try "$when"
  if [ "$(printf '%s' "$resp" | jq -r '.ok' 2>/dev/null)" != true ]; then
    echo "The other NAS did not answer or refused the request."
    kv_set "$conf" last_result unreachable
    rm -rf "$tmp"
    return 1
  fi
  n="$(printf '%s' "$resp" | jq '.items | length')"
  echo "${n} certificate(s) offered."
  for ((i = 0; i < n; i++)); do
    id="$(printf '%s' "$resp" | jq -r ".items[$i].id")"
    cms="$(printf '%s' "$resp" | jq -r ".items[$i].cms")"
    peer_store "$sid" "$id" "$cms" "$tmp"
    case $? in
      0) changed+=("$id") ;;
      1) rc=1 ;;
      # Unchanged, but not in DSM yet (an earlier installation failed).
      *)
        case "$(kv_get "$(meta_file "${id%_ecc}")" deploy_status)" in
          ok | queued) ;;
          *) [ "$(kv_get "$(meta_file "${id%_ecc}")" peer_source)" = "$sid" ] && cert_ready "$id" && changed+=("$id") ;;
        esac
        ;;
    esac
  done
  rm -rf "$tmp"
  kv_set "$conf" last_fetch "$when"
  kv_set "$conf" last_result "$([ "$rc" = 0 ] && echo ok || echo partial)"
  for id in "${changed[@]}"; do
    echo "Installing ${id%_ecc} in DSM ..."
    local ecc=()
    [ "${id%_ecc}" != "$id" ] && ecc=(--ecc)
    acme --deploy -d "${id%_ecc}" "${ecc[@]}" --deploy-hook advanced_acme_dsm || rc=1
  done
  return "$rc"
}

# peer_store SOURCE_ID CERT_ID CMS_B64 TMPDIR: 0 = stored a new certificate,
# 2 = nothing new, 1 = rejected.
peer_store() {
  local sid="$1" id="$2" cms="$3" tmp="$4" domain p f k d conf meta names alt keylen old new name
  domain="${id%_ecc}"
  name="${domain}"
  if ! valid_cert_id "$id" || [[ ! "$cms" =~ ^[A-Za-z0-9+/=]+$ ]]; then
    echo "${id}: rejected (invalid name)."
    return 1
  fi
  if ! kv_get "${PEER_SOURCES}/${sid}/source.conf" certs | tr ',' '\n' | grep -qxF "$id"; then
    echo "${id}: rejected (not agreed when pairing)."
    return 1
  fi
  if grep -qxF "$id" "${PEER_SOURCES}/${sid}/ignore" 2>/dev/null; then
    echo "${name}: skipped (removed on this NAS)."
    return 2
  fi
  p="${tmp}/${RANDOM}"
  mkdir -p "$p"
  printf '%s' "$cms" | base64 -d >"${p}/env.der" 2>/dev/null
  # Decrypt with our key; the content must be signed by the paired source.
  if ! openssl cms -decrypt -inform DER -in "${p}/env.der" -recip "$PEER_CRT" -inkey "$PEER_KEY" -binary \
    -out "${p}/signed.der" 2>/dev/null ||
    ! openssl cms -verify -inform DER -in "${p}/signed.der" -noverify -binary -signer "${p}/signer.pem" \
      -out "${p}/payload" 2>/dev/null ||
    [ "$(peer_id "${p}/signer.pem")" != "$sid" ]; then
    echo "${name}: rejected (not signed by the paired NAS)."
    return 1
  fi
  f="${p}/payload"
  if [ "$(kv_get "$f" format)" != aacme-peer-1 ] || [ "$(kv_get "$f" id)" != "$id" ] ||
    [ "$(kv_get "$f" peer)" != "$(peer_id "$PEER_CRT")" ]; then
    echo "${name}: rejected (does not belong to this request)."
    return 1
  fi
  for k in key cert chain; do
    kv_get "$f" "${k}_b64" | base64 -d >"${p}/${k}.pem" 2>/dev/null
  done
  # Key and certificate must belong together, and the certificate must be
  # for the domain it is sent as.
  if ! openssl x509 -noout -in "${p}/cert.pem" 2>/dev/null ||
    [ "$(openssl x509 -noout -pubkey -in "${p}/cert.pem" 2>/dev/null | sha256sum)" != \
    "$(openssl pkey -pubout -in "${p}/key.pem" 2>/dev/null | sha256sum)" ]; then
    echo "${name}: rejected (key and certificate do not match)."
    return 1
  fi
  names="$(peer_names "${p}/cert.pem")"
  if ! grep -qxF "$domain" <<<"$names"; then
    echo "${name}: rejected (certificate is not for this domain)."
    return 1
  fi
  d="${ACME_CFG}/${id}"
  conf="${d}/${domain}.conf"
  meta="$(meta_file "$domain")"
  if [ -f "$conf" ] && [ "$(acme_conf_get "$conf" Le_Webroot)" != "$PEER_WEBROOT" ]; then
    echo "${name}: skipped (this NAS obtains a certificate of that name itself)."
    return 1
  fi
  if [ -f "$conf" ] && [ "$(kv_get "$meta" peer_source)" != "$sid" ]; then
    echo "${name}: skipped (taken over from another NAS already)."
    return 1
  fi
  new="$(openssl x509 -noout -fingerprint -sha256 -in "${p}/cert.pem" 2>/dev/null)"
  if [ -s "${d}/${domain}.cer" ]; then
    old="$(openssl x509 -noout -fingerprint -sha256 -in "${d}/${domain}.cer" 2>/dev/null)"
    if [ "$old" = "$new" ]; then
      echo "${name}: unchanged."
      return 2
    fi
    # An older certificate (for example a replayed answer) never replaces a newer one.
    if [ "$(date_to_epoch "$(openssl x509 -noout -startdate -in "${p}/cert.pem" | sed 's/^notBefore=//')")" -lt \
      "$(date_to_epoch "$(openssl x509 -noout -startdate -in "${d}/${domain}.cer" | sed 's/^notBefore=//')")" ]; then
      echo "${name}: skipped (older than the certificate on this NAS)."
      return 2
    fi
  fi
  alt="$(grep -vxF "$domain" <<<"$names" | paste -sd, -)"
  if openssl pkey -noout -text -in "${p}/key.pem" 2>/dev/null | grep -q 'secp384r1\|P-384'; then
    keylen=ec-384
  elif openssl pkey -noout -text -in "${p}/key.pem" 2>/dev/null | grep -q 'prime256v1\|P-256'; then
    keylen=ec-256
  else
    keylen="$(openssl pkey -noout -text -in "${p}/key.pem" 2>/dev/null | sed -n 's/.*(\([0-9]*\) bit.*/\1/p' | head -n1)"
  fi
  # DSM 6 cannot install ECDSA certificates (error 5598).
  if [[ "$keylen" == ec-* ]] && ! ecc_supported; then
    echo "${name}: skipped (DSM 6 can install RSA certificates only; obtain an RSA certificate on the other NAS)."
    return 1
  fi
  mkdir -p "$d"
  (umask 077 && cp "${p}/key.pem" "${d}/${domain}.key")
  cp "${p}/cert.pem" "${d}/${domain}.cer"
  cp "${p}/chain.pem" "${d}/ca.cer"
  cat "${p}/cert.pem" "${p}/chain.pem" >"${d}/fullchain.cer"
  if [ ! -f "$conf" ]; then
    {
      printf "Le_Domain='%s'\nLe_Alt='%s'\nLe_Webroot='%s'\nLe_Keylength='%s'\n" "$domain" "${alt:-no}" "$PEER_WEBROOT" "$keylen"
    } >"$conf"
    touch "$meta"
    kv_set "$meta" peer_source "$sid"
    kv_set "$meta" provider peer
    [ -n "$(kv_get "$meta" dsm_desc_b64)" ] || kv_set "$meta" dsm_desc_b64 "$(b64enc "$domain")"
  fi
  acme_conf_set "$conf" Le_Alt "${alt:-no}"
  acme_conf_set "$conf" Le_CertCreateTime "$(date +%s)"
  acme_conf_set "$conf" Le_NextRenewTime "$PEER_NO_RENEW"
  activity_log peer_cert_received cert "$domain" name "$(kv_get "${PEER_SOURCES}/${sid}/source.conf" name)"
  echo "${name}: new certificate taken over, valid until $(openssl x509 -noout -enddate -in "${p}/cert.pem" | sed 's/^notAfter=//')."
  return 0
}

# job_peer_fetch [SOURCE_ID]: one source or all of them.
job_peer_fetch() {
  local sid rc=0 any=0
  echo "@@STEP peer_fetch"
  for sid in $(peer_source_ids); do
    [ -z "$1" ] || [ "$1" = "$sid" ] || continue
    any=1
    peer_fetch "$sid" || rc=1
  done
  if [ "$any" = 0 ]; then
    echo "No other NAS to fetch from."
  fi
  if [ "$rc" = 0 ]; then
    echo "@@DONE"
    return 0
  fi
  echo "@@FAIL peer_fetch"
  return 1
}

peer_source_ids() {
  local d
  for d in "$PEER_SOURCES"/*/; do
    d="$(basename "$d")"
    valid_peer_id "$d" && [ -f "${PEER_SOURCES}/${d}/cert.pem" ] && printf '%s\n' "$d"
  done
}

# cmd_peer_source_remove SOURCE_ID: forget a source; its certificates stay.
cmd_peer_source_remove() {
  valid_peer_id "$1" && [ -d "${PEER_SOURCES}/$1" ] || { printf '{"ok":false,"error":"peer_not_found"}'; return 0; }
  activity_log peer_source_removed name "$(kv_get "${PEER_SOURCES}/$1/source.conf" name)"
  rm -rf "${PEER_SOURCES:?}/$1"
  printf '{"ok":true}'
}

# peer_forget_cert CERT_ID: a taken-over certificate removed on this NAS is
# not taken over again.
peer_forget_cert() {
  local sid
  sid="$(kv_get "$(meta_file "${1%_ecc}")" peer_source)"
  valid_peer_id "$sid" && [ -d "${PEER_SOURCES}/${sid}" ] && printf '%s\n' "$1" >>"${PEER_SOURCES}/${sid}/ignore"
  return 0
}

# cmd_peer_status: both roles for the settings page.
cmd_peer_status() {
  local d id first=1 c ids
  printf '{"ok":true,"sources":['
  for id in $(peer_source_ids); do
    d="${PEER_SOURCES}/${id}/source.conf"
    [ "$first" = 1 ] || printf ','
    first=0
    printf '{"id":%s,"name":%s,"url":%s,"paired":%s,"last_fetch":%s,"last_try":%s,"last_result":%s}' \
      "$(json_str "$id")" "$(json_str "$(kv_get "$d" name)")" "$(json_str "$(kv_get "$d" url)")" \
      "$(json_num "$(kv_get "$d" paired)")" "$(json_num "$(kv_get "$d" last_fetch)")" \
      "$(json_num "$(kv_get "$d" last_try)")" "$(json_str "$(kv_get "$d" last_result)")"
  done
  printf '],"clients":['
  first=1
  for d in "$PEER_CLIENTS"/*/; do
    id="$(basename "$d")"
    valid_peer_id "$id" && [ -f "${d}client.conf" ] || continue
    c="${d}client.conf"
    ids="$(kv_get "$c" certs | tr ',' '\n' | jq -R . | jq -sc 'map(select(. != ""))')"
    [ "$first" = 1 ] || printf ','
    first=0
    printf '{"id":%s,"name":%s,"certs":%s,"paired":%s,"last_fetch":%s}' "$(json_str "$id")" \
      "$(json_str "$(kv_get "$c" name)")" "$ids" "$(json_num "$(kv_get "$c" paired)")" "$(json_num "$(kv_get "$c" last_fetch)")"
  done
  printf ']}'
}
