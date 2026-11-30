#!/bin/bash
# Expert console: which acme.sh calls run right away and which need the
# password of the signed-in administrator.
#
# acme.sh can run commands given as options (hooks, --reloadcmd, notify hooks,
# --openssl-bin, ...) and read or write any file its user may access. A list of
# such options would never be complete, so it is the other way round: calls
# made only of the options below run without further questions, everything else
# needs the password (and the 2-step verification code) for this one call.
# Neither is stored.

AACME_CONFIRM_DIR="${AACME_VAR}/confirm"
CONFIRM_MAX_FAILURES=5
CONFIRM_WINDOW_SECONDS=300

# expert_blocked ARGS...: options that would move, replace or update the
# package's acme.sh or its data. Never allowed, with no password either.
expert_blocked() {
  local a
  for a in "$@"; do
    case "$a" in
      --upgrade | --upgrade=* | --install* | --uninstall* | --auto-upgrade | --branch | -b | \
        --home | --config-home | --cert-home | --certhome | --accountconf)
        return 0
        ;;
    esac
  done
  return 1
}

# expert_safe ARGS...: the call consists only of well-known, harmless options.
expert_safe() {
  local opt val
  while [ $# -gt 0 ]; do
    opt="$1"
    shift
    case "$opt" in
      --list | --listraw | --info | --version | -v | --help | -h | --cron | --issue | --renew | -r | --renew-all | \
        --revoke | --remove | --deploy | --register-account | --list-profiles | --ecc | --force | -f | --staging | --test | \
        --ocsp | --ocsp-must-staple | --always-force-new-domain-key | --no-color)
        continue
        ;;
      --debug)
        # Optional value: acme.sh takes the next word unless it starts with "-".
        case "${1:-}" in
          "" | -*) ;;
          [0-3]) shift ;;
          *) return 1 ;;
        esac
        continue
        ;;
    esac
    # Options with a value. A value that starts with "-" could be read as
    # another option.
    [ $# -gt 0 ] || return 1
    val="$1"
    shift
    case "$opt" in
      -d | --domain) valid_domain "$val" ;;
      --dns) valid_plugin "$val" ;;
      --challenge-alias | --domain-alias) [ "$val" = no ] || [[ "$val" =~ ^[A-Za-z0-9_]([A-Za-z0-9_.-]*[A-Za-z0-9])?$ ]] ;;
      --server) valid_https_url "$val" || [[ "$val" =~ ^[A-Za-z0-9][A-Za-z0-9_.]*$ ]] ;;
      -k | --keylength) [[ "$val" =~ ^(ec-)?[0-9]{3,4}$ ]] ;;
      --days) [[ "$val" =~ ^-?[0-9]{1,3}$ ]] ;;
      --dnssleep) [[ "$val" =~ ^[0-9]{1,4}$ ]] ;;
      --revoke-reason) [[ "$val" =~ ^[0-9]{1,2}$ ]] ;;
      --valid-from | --valid-to) [[ "$val" =~ ^[+0-9][0-9TZdh:+-]{0,24}$ ]] ;;
      --cert-profile | --certificate-profile) [[ "$val" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]] ;;
      --preferred-chain) [[ "$val" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]{0,63}$ ]] ;;
      -m | --email | --accountemail) [[ "$val" =~ ^[A-Za-z0-9][A-Za-z0-9._%+-]*@[A-Za-z0-9.-]+$ ]] ;;
      --deploy-hook) [ "$val" = advanced_acme_dsm ] ;;
      *) false ;;
    esac || return 1
  done
  return 0
}

# confirm_slot: take one of the attempts allowed in the current five minutes.
# Every attempt takes its slot before the password is checked, and creating a
# folder either works or does not, so requests that arrive together cannot get
# more attempts than one after the other. Prints the slot.
confirm_slot() {
  local window i old
  window=$(($(date +%s) / CONFIRM_WINDOW_SECONDS))
  mkdir -p "$AACME_CONFIRM_DIR" || return 1
  for old in "$AACME_CONFIRM_DIR"/*-*; do
    [ -d "$old" ] || continue
    case "$(basename "$old")" in "${window}-"* | "$((window + 1))-"*) ;; *) rmdir "$old" 2>/dev/null ;; esac
  done
  for i in $(seq "$CONFIRM_MAX_FAILURES"); do
    if mkdir "${AACME_CONFIRM_DIR}/${window}-${i}" 2>/dev/null; then
      printf '%s' "${AACME_CONFIRM_DIR}/${window}-${i}"
      return 0
    fi
  done
  return 1
}

# confirm_password USER PASS [OTP]: check the password of the signed-in
# administrator against DSM, like a fresh sign-in. Sets CONFIRM_ERR. Wrong
# passwords are limited, so the console is no way to guess them.
confirm_password() {
  local user="$1" pass="$2" otp="$3" slot
  CONFIRM_ERR=""
  if [ -z "$pass" ]; then
    CONFIRM_ERR=confirm_required
    return 1
  fi
  if ! slot="$(confirm_slot)"; then
    CONFIRM_ERR=confirm_locked
    return 1
  fi
  if DSM_NO_DEVICE=1 dsm_login "$user" "$pass" "$otp"; then
    dsm_logout
    rmdir "$AACME_CONFIRM_DIR"/*-* 2>/dev/null
    return 0
  fi
  case "$DSM_ERR" in
    # The password was right, only the code is missing.
    403) CONFIRM_ERR=confirm_otp; rmdir "$slot" 2>/dev/null ;;
    406) CONFIRM_ERR=confirm_otp ;;
    unreachable | nosid) CONFIRM_ERR=confirm_unreachable; rmdir "$slot" 2>/dev/null ;;
    *) CONFIRM_ERR=confirm_failed ;;
  esac
  return 1
}
