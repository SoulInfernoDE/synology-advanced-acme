#!/bin/bash
# Optional updates of acme.sh to newer official releases.
#
# The bundled acme.sh in the package is never modified. A newer release is
# installed next to the data in ${ACME_UPDATED} and used while it is newer than
# the bundled version. Advanced ACME is only tested with the bundled version,
# so the GUI marks newer versions as experimental. Removing ${ACME_UPDATED}
# returns to the bundled version.
#
# A release is only installed when lib/acmeverify.py finds that its content is
# what the author of acme.sh signed. Until then nothing from it is executed.
# Automatic updates also wait some days after a release was first seen, so a
# release that turns out to be bad can be withdrawn.

ACME_RELEASES_API="${AACME_ACME_RELEASES_API:-https://api.github.com/repos/acmesh-official/acme.sh/releases/latest}"
# {tag} is replaced by the release tag. Assigned in two steps: a "}" inside
# ${VAR:-default} would end the expansion early.
ACME_TARBALL_URL='https://github.com/acmesh-official/acme.sh/archive/refs/tags/{tag}.tar.gz'
[ -n "${AACME_ACME_TARBALL_URL:-}" ] && ACME_TARBALL_URL="$AACME_ACME_TARBALL_URL"
ACME_GIT_API="${AACME_ACME_GIT_API:-https://api.github.com/repos/acmesh-official/acme.sh/git}"
ACME_SIGNERS="${AACME_ACME_SIGNERS:-${AACME_TARGET}/share/acme.sh.signers}"
ACME_UPDATE_STATE="${AACME_VAR}/acme_update.conf"
ACME_AUTO_WAIT_DAYS=7

valid_release_tag() { [[ "$1" =~ ^v?[0-9]+(\.[0-9]+){1,3}$ ]]; }

# acme_latest_release: print the tag of the latest acme.sh release and cache it.
acme_latest_release() {
  local tag
  tag="$(curl -fsSL --max-time 20 -H "Accept: application/vnd.github+json" "$ACME_RELEASES_API" 2>/dev/null |
    grep -o '"tag_name" *: *"[^"]*"' | head -n1 | sed 's/.*"\([^"]*\)"$/\1/')"
  valid_release_tag "$tag" || return 1
  touch "$ACME_UPDATE_STATE"
  kv_set "$ACME_UPDATE_STATE" latest "$tag"
  kv_set "$ACME_UPDATE_STATE" checked "$(date +%s)"
  if [ "$(kv_get "$ACME_UPDATE_STATE" seen_tag)" != "$tag" ]; then
    kv_set "$ACME_UPDATE_STATE" seen_tag "$tag"
    kv_set "$ACME_UPDATE_STATE" seen_time "$(date +%s)"
  fi
  printf '%s' "$tag"
}

# used_dns_plugins: DNS plugins referenced by the managed certificates.
used_dns_plugins() {
  local conf w
  for conf in "$ACME_CFG"/*/*.conf; do
    [ -f "$conf" ] || continue
    w="$(acme_conf_get "$conf" Le_Webroot)"
    printf '%s\n' ${w//,/ }
  done | grep '^dns_' | sort -u
}

# cmd_acme_check: JSON with the latest release and whether it is an update.
cmd_acme_check() {
  local tag
  if ! acme_updates_allowed; then
    printf '{"ok":false,"error":"acme_update_disabled"}'
    return 0
  fi
  if ! tag="$(acme_latest_release)"; then
    printf '{"ok":false,"error":"acme_check_failed"}'
    return 0
  fi
  printf '{"ok":true,"latest":%s,"update_available":%s}' "$(json_str "${tag#v}")" \
    "$(json_bool "$(version_gt "${tag#v}" "$(acme_sh_version)" && echo 1)")"
}

# acme_fetch URL FILE: download over HTTPS, at most 20 MB.
acme_fetch() { curl -fsSL --max-time 300 --max-filesize 20971520 "$1" -o "$2"; }

# acme_download_verified TAG TMP OUT: download the release and unpack it into
# the new folder OUT, if its content is what the author signed.
acme_download_verified() {
  local tag="$1" tmp="$2" out="$3" hash v placeholder="{tag}"
  v=(python3 -I "${AACME_TARGET}/lib/acmeverify.py" --tag "$tag" --signers "$ACME_SIGNERS"
    --ref "$tmp/ref.json" --tag-json "$tmp/tag.json" --commit-json "$tmp/commit.json" --archive "$tmp/acme.tar.gz")
  if ! acme_fetch "${ACME_GIT_API}/ref/tags/${tag}" "$tmp/ref.json"; then
    echo "Download failed."
    return 1
  fi
  hash="$("${v[@]}" --print tag)" || { echo "$hash"; return 1; }
  if ! acme_fetch "${ACME_GIT_API}/tags/${hash}" "$tmp/tag.json"; then
    echo "Download failed."
    return 1
  fi
  hash="$("${v[@]}" --print commit)" || { echo "$hash"; return 1; }
  if ! acme_fetch "${ACME_GIT_API}/commits/${hash}" "$tmp/commit.json" ||
    ! acme_fetch "${ACME_TARBALL_URL//"$placeholder"/$tag}" "$tmp/acme.tar.gz"; then
    echo "Download failed."
    return 1
  fi
  "${v[@]}" --out "$out"
}

# job_acme_update [TAG]: install the given (default: latest) acme.sh release.
job_acme_update() {
  local tag="${1:-}" tmp src ver new old
  echo "@@STEP acme_update"
  if ! acme_updates_allowed; then
    echo "acme.sh updates are disabled in this build of the package. acme.sh is updated with the package."
    echo "@@FAIL acme_update"
    return 1
  fi
  if [ -z "$tag" ]; then
    echo "Looking up the latest acme.sh release..."
    if ! tag="$(acme_latest_release)"; then
      echo "Could not determine the latest acme.sh release."
      echo "@@FAIL acme_update"
      return 1
    fi
  fi
  valid_release_tag "$tag" || { echo "Invalid release tag: $tag"; echo "@@FAIL acme_update"; return 1; }
  ver="${tag#v}"
  echo "Active acme.sh: $(acme_sh_version) (bundled: $(acme_sh_version "$ACME_BUNDLED"))"
  if ! version_gt "$ver" "$(acme_sh_version)"; then
    echo "acme.sh $ver is not newer than the active version. Nothing to do."
    echo "@@INFO up_to_date"
    echo "@@DONE"
    return 0
  fi

  tmp="${AACME_VAR}/acme-sh.tmp"
  new="${AACME_VAR}/acme-sh.new"
  old="${AACME_VAR}/acme-sh.old"
  rm -rf "$tmp" "$new" "$old"
  mkdir -p "$tmp"
  src="$tmp/src"
  echo "Downloading acme.sh $ver and checking its signature..."
  if ! acme_download_verified "$tag" "$tmp" "$src"; then
    echo "acme.sh $ver was not installed. Nothing was changed."
    rm -rf "$tmp"
    echo "@@FAIL acme_update"
    return 1
  fi
  # Sanity checks: right version, and the parts Advanced ACME relies on.
  if [ "$(acme_sh_version "$src")" != "$ver" ] ||
    [ ! -f "$src/deploy/synology_dsm.sh" ] || [ ! -f "$src/dnsapi/dns_ionos.sh" ] ||
    ! sh "$src/acme.sh" --version >/dev/null 2>&1; then
    echo "The downloaded archive does not look like acme.sh $ver. Nothing was changed."
    rm -rf "$tmp"
    echo "@@FAIL acme_update"
    return 1
  fi
  # Every DNS plugin used by an existing certificate must still be there,
  # otherwise renewals would fail after the update.
  local plugin missing=""
  for plugin in $(used_dns_plugins); do
    [ -f "$src/dnsapi/${plugin}.sh" ] || missing="$missing $plugin"
  done
  if [ -n "$missing" ]; then
    echo "acme.sh $ver no longer contains DNS plugins used by your certificates:$missing"
    echo "Nothing was changed."
    rm -rf "$tmp"
    echo "@@FAIL acme_update"
    return 1
  fi
  mkdir -p "$new"
  cp -a "$src/acme.sh" "$src/dnsapi" "$src/deploy" "$src/notify" "$new/"
  acme_patch "$new/acme.sh"
  [ -f "$src/LICENSE.md" ] && cp "$src/LICENSE.md" "$new/"
  # Our deploy hook must sit next to acme.sh's own hooks.
  cp "${ACME_BUNDLED}/deploy/advanced_acme_dsm.sh" "$new/deploy/"
  chmod 755 "$new/acme.sh"
  rm -rf "$tmp"

  [ -d "$ACME_UPDATED" ] && mv "$ACME_UPDATED" "$old"
  mv "$new" "$ACME_UPDATED"
  rm -rf "$old"
  touch "$ACME_UPDATE_STATE"
  kv_set "$ACME_UPDATE_STATE" installed "$ver"
  kv_set "$ACME_UPDATE_STATE" installed_time "$(date +%s)"
  echo "acme.sh $ver installed. Advanced ACME was tested with the bundled acme.sh $(acme_sh_version "$ACME_BUNDLED"); newer versions are experimental."
  echo "@@DONE"
  notify_admins acme_updated
  return 0
}

# cmd_acme_revert: go back to the bundled acme.sh.
cmd_acme_revert() {
  if ! lock_acquire 30; then
    printf '{"ok":false,"error":"busy"}'
    return 0
  fi
  rm -rf "$ACME_UPDATED"
  kv_del "$ACME_UPDATE_STATE" installed
  lock_release
  printf '{"ok":true,"version":%s}' "$(json_str "$(acme_sh_version "$ACME_BUNDLED")")"
}

# acme_auto_update_due: auto update enabled and last check older than a day.
acme_auto_update_due() {
  local last
  acme_updates_allowed || return 1
  [ "$(setting acme_auto_update)" = "1" ] || return 1
  last="$(kv_get "$ACME_UPDATE_STATE" auto_checked 0)"
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  [ $(($(date +%s) - last)) -ge 86400 ]
}

# acme_auto_waited TAG: the release has been known for long enough.
acme_auto_waited() {
  local seen
  [ "$(kv_get "$ACME_UPDATE_STATE" seen_tag)" = "$1" ] || return 1
  seen="$(kv_get "$ACME_UPDATE_STATE" seen_time)"
  [[ "$seen" =~ ^[0-9]+$ ]] || return 1
  [ $(($(date +%s) - seen)) -ge $((ACME_AUTO_WAIT_DAYS * 86400)) ]
}

# acme_auto_tag: print the release to install automatically now, if any. Asks
# once a day and leaves new releases alone until the waiting time is over.
acme_auto_tag() {
  local tag
  acme_auto_update_due || return 1
  touch "$ACME_UPDATE_STATE"
  kv_set "$ACME_UPDATE_STATE" auto_checked "$(date +%s)"
  tag="$(acme_latest_release)" || return 1
  version_gt "${tag#v}" "$(acme_sh_version)" && acme_auto_waited "$tag" || return 1
  printf '%s' "$tag"
}
