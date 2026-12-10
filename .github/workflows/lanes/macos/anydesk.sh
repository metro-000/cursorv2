# .github/workflows/lanes/macos/anydesk.sh  (full replacement)
#!/bin/bash
# Step 2: install anydesk (client + service), set the unattended password, read
# the id. On macOS unattended access needs the AnyDesk Service: portable mode
# does not support it, which is why --set-password kept failing.
#
# Env: ANYDESK_PASSWORD (optional), ANYDESK_ALIAS, TAILSCALE_IP,
#      HUB_URL, HUB_TOKEN
set -euo pipefail
log() { printf '[anydesk] %s\n' "$*"; }

AD=/Applications/AnyDesk.app/Contents/MacOS/AnyDesk
if [ ! -x "$AD" ]; then
  tmp="$(mktemp -d)"
  dmg="$tmp/AnyDesk.dmg"
  mp="$tmp/mnt"
  mkdir -p "$mp"

  log "downloading anydesk.dmg"
  curl -fL --connect-timeout 20 --max-time 600 --retry 3 --retry-delay 5 \
    -o "$dmg" https://download.anydesk.com/anydesk.dmg
  log "downloaded $(du -h "$dmg" | cut -f1)"

  log "mounting"
  hdiutil attach "$dmg" -nobrowse -noautoopen -noverify -mountpoint "$mp" </dev/null >/dev/null
  src="$(find "$mp" -maxdepth 3 -name AnyDesk.app -type d | head -1)"
  if [ -z "$src" ]; then
    log "AnyDesk.app not found inside the dmg"
    hdiutil detach "$mp" >/dev/null 2>&1 || true
    exit 1
  fi
  rm -rf /Applications/AnyDesk.app
  cp -R "$src" /Applications/
  hdiutil detach "$mp" >/dev/null 2>&1 || true
  log "copied to /Applications"
  xattr -dr com.apple.quarantine /Applications/AnyDesk.app 2>/dev/null || true
fi

# run a command in the background and kill it after N seconds, so a GUI
# authorization dialog can never hang the job
run_capped() {
  secs="$1"
  shift
  "$@" &
  p=$!
  i=0
  while kill -0 "$p" 2>/dev/null; do
    if [ "$i" -ge "$secs" ]; then
      kill "$p" 2>/dev/null || true
      wait "$p" 2>/dev/null || true
      return 124
    fi
    sleep 1
    i=$((i + 1))
  done
  wait "$p"
}

service_present() {
  compgen -G "/Library/LaunchDaemons/*anydesk*" >/dev/null && return 0
  [ -d /etc/anydesk ] && return 0
  return 1
}

# --- service (required for unattended access) ------------------------------
if service_present; then
  log "anydesk service already present"
else
  log "installing anydesk service (admin)"
  if run_capped 90 sudo -n "$AD" --install >/tmp/ad-install.log 2>&1; then
    log "service install returned 0"
  else
    rc=$?
    log "service install rc=$rc"
    sed -n '1,10p' /tmp/ad-install.log 2>/dev/null || true
  fi
  if service_present; then
    log "service present"
  else
    log "service still missing — unattended password may not stick"
  fi
fi

log "launching"
open -a AnyDesk >/dev/null 2>&1 || true
for _ in $(seq 1 20); do
  pgrep -x AnyDesk >/dev/null && break
  sleep 2
done
if ! pgrep -x AnyDesk >/dev/null; then
  log "AnyDesk did not start; launching binary directly in background"
  "$AD" >/dev/null 2>&1 &
fi
sleep 8

# --- password --------------------------------------------------------------
pw="${ANYDESK_PASSWORD:-}"
if [ -z "$pw" ]; then
  pw="Hybrid$(openssl rand -hex 4)"
  log "generated password"
fi

pw_ok=0
try_pw() {
  label="$1"
  shift
  rc=0
  if "$@" >/tmp/ad-setpw.log 2>&1; then
    log "password set ($label)"
    pw_ok=1
    return 0
  else
    rc=$?
    log "$label failed rc=$rc"
    sed -n '1,5p' /tmp/ad-setpw.log 2>/dev/null || true
    return 1
  fi
}

log "setting password"
try_pw "sudo+stdin" sh -c 'printf "%s\n" "$1" | sudo -n "$2" --set-password' _ "$pw" "$AD" || true
if [ "$pw_ok" != "1" ]; then
  try_pw "sudo+argv" sudo -n "$AD" --set-password "$pw" || true
fi
if [ "$pw_ok" != "1" ]; then
  try_pw "sudo+stdin+full_access" \
    sh -c 'printf "%s\n" "$1" | sudo -n "$2" --set-password _full_access' _ "$pw" "$AD" || true
fi
if [ "$pw_ok" != "1" ]; then
  try_pw "user+stdin" sh -c 'printf "%s\n" "$1" | "$2" --set-password' _ "$pw" "$AD" || true
fi

# verify by looking for the stored hash, not just the exit code
if sudo -n grep -qi '^ad\.anynet\.pwd_hash=' /etc/anydesk/service.conf 2>/dev/null; then
  log "password hash present in /etc/anydesk/service.conf"
  pw_ok=1
elif grep -qi '^ad\.anynet\.pwd_hash=' "$HOME/.anydesk/service.conf" 2>/dev/null; then
  log "password hash present in ~/.anydesk/service.conf"
  pw_ok=1
else
  log "no password hash found in either service.conf"
fi

if [ "$pw_ok" != "1" ]; then
  log "diagnostics:"
  sudo -n ls -la /etc/anydesk 2>&1 | sed -n '1,12p' || true
  ls -la "$HOME/.anydesk" 2>&1 | sed -n '1,12p' || true
  shopt -s nullglob
  daemons=(/Library/LaunchDaemons/*anydesk*)
  if [ "${#daemons[@]}" -eq 0 ]; then
    log "no anydesk launch daemon"
  else
    printf '%s\n' "${daemons[@]}"
  fi
fi

if [ -n "${ANYDESK_ALIAS:-}" ]; then
  "$AD" --set-alias "$ANYDESK_ALIAS" >/dev/null 2>&1 || true
fi

log "fetching id"
id=""
for i in $(seq 1 45); do
  id="$("$AD" --get-id 2>/dev/null | head -1 | tr -d ' \r')"
  [ -n "$id" ] && [ "$id" != "0" ] && break
  if [ "$i" = "15" ]; then
    log "still no id; re-opening app"
    open -a AnyDesk >/dev/null 2>&1 || true
  fi
  sleep 4
done
if [ -z "$id" ] || [ "$id" = "0" ]; then
  log "no id assigned"
  exit 1
fi
log "valid id found: $id"
echo "::notice title=AnyDesk id::$id"

if [ "$pw_ok" != "1" ]; then
  pw="UNSET - accept session manually"
fi

if [ -n "${GITHUB_ENV:-}" ]; then
  { echo "ANYDESK_ID=$id"; echo "ANYDESK_PW=$pw"; } >> "$GITHUB_ENV"
fi
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### macOS lane"
    echo ""
    echo "| field | value |"
    echo "|---|---|"
    echo "| anydesk id | \`$id\` |"
    echo "| password | \`$pw\` |"
    echo "| alias | ${ANYDESK_ALIAS:-—} |"
    echo "| tailscale | ${TAILSCALE_IP:-—} |"
  } >> "$GITHUB_STEP_SUMMARY"
fi

if [ -n "${HUB_URL:-}" ] && [ -n "${HUB_TOKEN:-}" ]; then
  bash "${GITHUB_WORKSPACE:-.}/.github/workflows/scripts/report.sh" \
    macos "$id" "${TAILSCALE_IP:-}" "$(hostname)" || log "hub report failed"
fi
