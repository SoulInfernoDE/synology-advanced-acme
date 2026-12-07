#!/usr/bin/env sh
# shellcheck disable=SC2034

# Advanced ACME deploy hook for Synology DSM.
#
# Thin wrapper around acme.sh's own synology_dsm hook that
#  - takes the DSM account from the package's protected secrets file instead of
#    storing it a second time in every domain config,
#  - detects how DSM is reachable on this NAS (HTTP or HTTPS on localhost),
#  - picks the DSM certificate description chosen in the GUI,
#  - records the deploy result for the GUI and remembers new 2FA device tokens.
#
# Without a DSM account the certificate is handed to the DSM task "Advanced
# ACME" instead (see lib/dsmtask.sh), which installs it as root.
#
# Usage: acme.sh --deploy -d example.com --deploy-hook advanced_acme_dsm

advanced_acme_dsm_deploy() {
  _aad_domain="$1"
  _aad_var="$(dirname "$LE_CONFIG_HOME")"
  _aad_secrets="$_aad_var/secrets/dsm.conf"
  _aad_meta="$_aad_var/meta/$(printf '%s' "$_aad_domain" | sed 's/^\*/_wildcard_/').conf"
  _aad_settings="$_aad_var/settings.conf"

  if [ ! -s "$2" ] || [ ! -s "$3" ]; then
    _err "Certificate or key file missing for $_aad_domain, nothing to deploy."
    _aad_status "fail" "cert_missing"
    return 1
  fi

  if [ -f "$_aad_var/dsm-task/task.conf" ]; then
    _aad_task_deploy "$@"
    return $?
  fi

  if [ ! -f "$_aad_secrets" ]; then
    _err "No DSM account configured. Open Advanced ACME > Settings > DSM account."
    _aad_status "fail" "dsm_no_credentials"
    return 1
  fi

  SYNO_USERNAME="$(_aad_kv "$_aad_secrets" user)"
  SYNO_PASSWORD="$(_aad_kv "$_aad_secrets" pass | base64 -d 2>/dev/null)"
  SYNO_DEVICE_ID="$(_aad_kv "$_aad_secrets" device_id)"
  SYNO_DEVICE_NAME="$(_aad_kv "$_aad_settings" dsm_device_name)"
  [ -n "$SYNO_DEVICE_NAME" ] || SYNO_DEVICE_NAME="AdvancedACME"
  # OTP is only passed in when the GUI asked the user for a fresh code.
  SYNO_OTP_CODE="${AACME_DSM_OTP:-}"
  [ -n "$SYNO_OTP_CODE" ] && SYNO_DEVICE_ID=""
  SYNO_USE_TEMP_ADMIN=""
  export SYNO_USERNAME SYNO_PASSWORD SYNO_DEVICE_ID SYNO_DEVICE_NAME SYNO_OTP_CODE

  # Certificate description in DSM (empty = DSM default certificate). Without a
  # stored name the certificate goes under its domain, never into the default.
  if grep -q '^dsm_desc_b64=' "$_aad_meta" 2>/dev/null; then
    SYNO_CERTIFICATE="$(_aad_kv "$_aad_meta" dsm_desc_b64 | base64 -d 2>/dev/null)"
  else
    SYNO_CERTIFICATE="$_aad_domain"
  fi
  SYNO_CREATE=1
  export SYNO_CERTIFICATE SYNO_CREATE

  _aad_detect
  export SYNO_SCHEME SYNO_HOSTNAME SYNO_PORT
  # Only the local DSM connection skips TLS verification: the NAS certificate
  # cannot match "localhost". This runs in a subshell of acme.sh's _deploy, so
  # ACME server requests are not affected.
  if [ "$SYNO_SCHEME" = "https" ] && [ "$SYNO_HOSTNAME" = "localhost" ]; then
    HTTPS_INSECURE=1
  fi

  # The synology_dsm hook falls back to values saved in the domain config when
  # a variable is empty (e.g. "" for the DSM default certificate). Our settings
  # are the single source of truth, so drop those saved values first.
  # A stored 2FA secret next to the password would undo the second factor, and
  # the SynoToken stays on.
  SYNO_TOTP_SECRET=""
  SYNO_USE_TOKEN=""
  export SYNO_TOTP_SECRET SYNO_USE_TOKEN
  _aad_forget SYNO_CERTIFICATE SYNO_DEVICE_ID SYNO_USERNAME SYNO_PASSWORD SYNO_TOTP_SECRET SYNO_USE_TOKEN

  _aad_hook="$(dirname "$_deployApi")/synology_dsm.sh"
  if ! . "$_aad_hook"; then
    _err "Cannot load $_aad_hook"
    _aad_status "fail" "hook_missing"
    return 1
  fi

  # The same pause Advanced ACME keeps between a sign-out and the next sign-in
  # of an account: DSM sometimes drops such a session (error 119).
  _aad_logouts="$_aad_var/dsm_logouts"
  _aad_who="$(printf '%s' "$SYNO_USERNAME" | md5sum | cut -c1-16)"
  _aad_last="$(_aad_kv "$_aad_logouts" "$_aad_who")"
  _aad_gap="${AACME_DSM_LOGOUT_GAP:-3}"
  case "$_aad_last" in
    '' | *[!0-9]*) ;;
    *)
      _aad_wait=$((_aad_gap - ($(date +%s) - _aad_last)))
      [ "$_aad_wait" -gt 0 ] && [ "$_aad_wait" -le "$_aad_gap" ] && sleep "$_aad_wait"
      ;;
  esac

  if synology_dsm_deploy "$@"; then
    _aad_rc=0
  else
    _aad_rc=1
  fi
  # synology_dsm signs out at the end.
  _aad_kvset "$_aad_logouts" "$_aad_who" "$(date +%s)"

  # Keep the DSM account only in the secrets file, not in the domain config.
  _aad_forget SYNO_USERNAME SYNO_PASSWORD SYNO_DEVICE_ID

  if [ "$_aad_rc" = 0 ]; then
    if [ -n "$SYNO_DEVICE_ID" ] && [ "$SYNO_DEVICE_ID" != "$(_aad_kv "$_aad_secrets" device_id)" ]; then
      _aad_kvset "$_aad_secrets" device_id "$SYNO_DEVICE_ID"
    fi
    _aad_status "ok" ""
  else
    _aad_status "fail" "deploy_failed"
  fi
  return "$_aad_rc"
}

# _aad_task_deploy DOMAIN KEY CERT CA FULLCHAIN: queue the certificate for the
# DSM task and wait for its result. The task checks for requests every few
# seconds.
_aad_task_deploy() {
  _aad_q="$_aad_var/dsm-task/queue"
  _aad_run="${AACME_TASK_RUN:-/run/advanced-acme}"
  # The DSM task only accepts plain file names: "*.example.com" (wildcard as
  # main name) becomes "_wildcard_.example.com".
  _aad_name="$(basename "$(dirname "$2")" | sed 's/^\*/_wildcard_/')"
  _aad_nonce="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  if grep -q '^dsm_desc_b64=' "$_aad_meta" 2>/dev/null; then
    _aad_desc_b64="$(_aad_kv "$_aad_meta" dsm_desc_b64)"
  else
    _aad_desc_b64="$(printf '%s' "$_aad_domain" | base64 | tr -d '\n')"
  fi
  mkdir -p "$_aad_q"
  _aad_req="$_aad_q/.${_aad_name}.$$"
  {
    printf 'nonce=%s\ndomain=%s\ndesc_b64=%s\n' "$_aad_nonce" "$_aad_domain" "$_aad_desc_b64"
    printf 'key_b64=%s\n' "$(base64 <"$2" | tr -d '\n')"
    printf 'cert_b64=%s\n' "$(base64 <"$3" | tr -d '\n')"
    printf 'chain_b64=%s\n' "$(base64 <"$4" | tr -d '\n')"
  } >"$_aad_req" && chmod 600 "$_aad_req" && mv -f "$_aad_req" "$_aad_q/${_aad_name}.req"
  _info "Handed over to the DSM task \"Advanced ACME\", waiting for it to install the certificate..."
  _aad_i=0
  while [ "$_aad_i" -lt "${AACME_TASK_WAIT:-150}" ]; do
    if [ "$(_aad_kv "$_aad_run/${_aad_name}.result" nonce)" = "$_aad_nonce" ]; then
      if [ "$(_aad_kv "$_aad_run/${_aad_name}.result" status)" = ok ]; then
        _info "The DSM task installed the certificate."
        _aad_status "ok" ""
        return 0
      fi
      _err "The DSM task could not install the certificate (error $(_aad_kv "$_aad_run/${_aad_name}.result" code))."
      _aad_status "fail" "task_$(_aad_kv "$_aad_run/${_aad_name}.result" code)"
      return 1
    fi
    sleep 2
    _aad_i=$((_aad_i + 2))
  done
  _info "The DSM task has not run yet. It will install the certificate at its next run."
  echo "@@INFO deploy_queued"
  _aad_status "queued" ""
  return 0
}

# Remove saved deploy values from the domain config. acme.sh sourced that file
# before calling the hook and _readdomainconf falls back to the shell variable
# of the same name, so the SAVED_* variables are unset as well.
_aad_forget() {
  for _aad_key in "$@"; do
    _cleardeployconf "$_aad_key"
    unset "SAVED_$_aad_key"
  done
}

_aad_kv() {
  [ -f "$1" ] || return 0
  sed -n "s/^$2=//p" "$1" | head -n1
}

_aad_kvset() {
  _aad_tmp="$1.tmp.$$"
  { grep -v "^$2=" "$1" 2>/dev/null; printf '%s=%s\n' "$2" "$3"; } >"$_aad_tmp" && mv -f "$_aad_tmp" "$1"
  chmod 600 "$1" 2>/dev/null
}

_aad_status() {
  mkdir -p "$(dirname "$_aad_meta")"
  [ -f "$_aad_meta" ] || : >"$_aad_meta"
  _aad_kvset "$_aad_meta" deploy_status "$1"
  _aad_kvset "$_aad_meta" deploy_error "$2"
  _aad_kvset "$_aad_meta" deploy_time "$(date +%s)"
}

# _aad_ports http|https: the ports DSM may use (see dsm_ports in lib/dsm.sh).
_aad_ports() {
  if [ "$1" = https ]; then
    set -- .ssl.port secure_admin_port _https 5001
  else
    set -- .port admin_port "" 5000
  fi
  {
    jq -r "$1 // empty" "${AACME_DSM_JSON:-/usr/syno/etc/www/DSM.json}" 2>/dev/null
    for _aad_name in dms dsm; do
      sed -n "/^\[${_aad_name}$3\]/,/^\[/s/^dst\.ports=\"\{0,1\}\([0-9]*\)\/tcp.*/\1/p" \
        "${AACME_DSM_SC:-/usr/syno/etc/services.d/synow3.sc}" 2>/dev/null
    done
    sed -n "s/^$2=\"\{0,1\}\([0-9]*\)\"\{0,1\}\$/\1/p" "${AACME_SYNOINFO:-/etc/synoinfo.conf}" 2>/dev/null
    echo "$4"
  } | grep -E '^[0-9]{1,5}$' | awk '!seen[$0]++'
}

# Without a fixed connection in the settings: plain HTTP is only used on
# localhost, other hosts get the password over verified HTTPS.
_aad_detect() {
  SYNO_HOSTNAME="$(_aad_kv "$_aad_settings" dsm_host)"
  [ -n "$SYNO_HOSTNAME" ] || SYNO_HOSTNAME=localhost
  SYNO_SCHEME="$(_aad_kv "$_aad_settings" dsm_scheme)"
  SYNO_PORT="$(_aad_kv "$_aad_settings" dsm_port)"
  [ -n "$SYNO_SCHEME" ] && [ -n "$SYNO_PORT" ] && return 0
  if [ -n "$SYNO_SCHEME" ]; then
    _aad_schemes="$SYNO_SCHEME"
  elif [ "$SYNO_HOSTNAME" = localhost ]; then
    _aad_schemes="http https"
  else
    _aad_schemes=https
  fi
  for _aad_scheme in $_aad_schemes; do
    _aad_k=""
    [ "$_aad_scheme" = https ] && [ "$SYNO_HOSTNAME" = localhost ] && _aad_k=-k
    for _aad_port in ${SYNO_PORT:-$(_aad_ports "$_aad_scheme")}; do
      # shellcheck disable=SC2086
      if curl -s $_aad_k --max-time 10 "$_aad_scheme://$SYNO_HOSTNAME:$_aad_port/webapi/query.cgi?api=SYNO.API.Info&version=1&method=query&query=SYNO.API.Auth" 2>/dev/null | grep -q '"SYNO.API.Auth"'; then
        SYNO_SCHEME="$_aad_scheme"
        SYNO_PORT="$_aad_port"
        return 0
      fi
    done
  done
  SYNO_SCHEME="$_aad_scheme"
  [ -n "$SYNO_PORT" ] || SYNO_PORT="$(_aad_ports "$_aad_scheme" | head -n1)"
}
