#!/bin/bash
# Step 2: install AnyDesk (client + privileged helper + system service), set the
# unattended password, read the id.
#
# Why the service: on macOS the unattended password and the listening backend
# live in the AnyDesk Service. Portable mode (app dragged out of the dmg) has no
# service, so the CLI answers "Could not connect to the anydesk service" and
# --set-password can never succeed.
#
# The official installer blesses its helper with SMJobBless, which pops a GUI
# authorization dialog that nobody can click on a hosted runner. So we install
# the already-signed helper ourselves (same files a real install creates), then
# let the signed app + helper install and start the service over XPC, which does
# not take an authorization ref. A hand-written daemon plist is the fallback.
#
# Env: ANYDESK_PASSWORD (optional), ANYDESK_ALIAS, TAILSCALE_IP,
#      HUB_URL, HUB_TOKEN
set -euo pipefail
log() { printf '[anydesk] %s\n' "$*"; }

APP=/Applications/AnyDesk.app
AD=$APP/Contents/MacOS/AnyDesk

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
  rm -rf "$APP"
  cp -R "$src" /Applications/
  hdiutil detach "$mp" >/dev/null 2>&1 || true
  log "copied to /Applications"
  xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
fi

# run a command in the background and kill it (and its children) after N
# seconds, so a GUI authorization dialog can never hang the job
run_capped() {
  secs="$1"
  shift
  "$@" &
  p=$!
  i=0
  while kill -0 "$p" 2>/dev/null; do
    if [ "$i" -ge "$secs" ]; then
      pkill -TERM -P "$p" 2>/dev/null || true
      kill "$p" 2>/dev/null || true
      wait "$p" 2>/dev/null || true
      return 124
    fi
    sleep 1
    i=$((i + 1))
  done
  wait "$p"
}

# --- privileged helper (what SMJobBless would have created) ----------------
HELPER_SRC=$APP/Contents/Library/LaunchServices/com.philandro.anydesk.Helper
HELPER_DST=/Library/PrivilegedHelperTools/com.philandro.anydesk.Helper
HELPER_PLIST=/Library/LaunchDaemons/com.philandro.anydesk.Helper.plist
SERVICE_PLIST=/Library/LaunchDaemons/com.philandro.anydesk.service.plist
LABEL_SERVICE=com.philandro.anydesk.service

ensure_helper() {
  if [ ! -x "$HELPER_DST" ] || ! cmp -s "$HELPER_SRC" "$HELPER_DST"; then
    log "installing privileged helper"
    sudo -n mkdir -p /Library/PrivilegedHelperTools
    sudo -n cp "$HELPER_SRC" "$HELPER_DST"
    sudo -n chown root:wheel "$HELPER_DST"
    sudo -n chmod 544 "$HELPER_DST"
  else
    log "privileged helper already in place"
  fi

  # exact plist SMJobBless writes: label + mach service, executable is
  # /Library/PrivilegedHelperTools/<label>
  sudo -n tee "$HELPER_PLIST" >/dev/null <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.philandro.anydesk.Helper</string>
	<key>MachServices</key>
	<dict>
		<key>com.philandro.anydesk.Helper</key>
		<true/>
	</dict>
</dict>
</plist>
PLIST
  sudo -n chown root:wheel "$HELPER_PLIST"
  sudo -n chmod 644 "$HELPER_PLIST"

  sudo -n launchctl bootout system/com.philandro.anydesk.Helper >/dev/null 2>&1 || true
  if ! out="$(sudo -n launchctl bootstrap system "$HELPER_PLIST" 2>&1)"; then
    log "helper bootstrap: $out"
  fi
  for _ in $(seq 1 10); do
    sudo -n launchctl print system/com.philandro.anydesk.Helper >/dev/null 2>&1 && break
    sleep 1
  done
  if sudo -n launchctl print system/com.philandro.anydesk.Helper >/dev/null 2>&1; then
    log "helper loaded"
  else
    log "helper NOT loaded"
  fi
}

# stale portable configs from earlier runs confuse the CLI about whether it is
# in portable or installed mode
if [ -n "${HOME:-}" ]; then
  sudo -n rm -rf "$HOME/.anydesk"
fi
sudo -n rm -rf /var/root/.anydesk

ensure_helper

# --- let anydesk install its own service over the helper's xpc -------------
try_cmd() {
  label="$1"
  shift
  rc=0
  log "trying $label"
  if run_capped 90 "$@" >"/tmp/ad-$label.log" 2>&1; then
    rc=0
  else
    rc=$?
  fi
  log "$label rc=$rc"
  sed -n '1,12p' "/tmp/ad-$label.log" 2>/dev/null || true
}

if [ ! -f "$SERVICE_PLIST" ]; then
  try_cmd install sudo -n "$AD" --install
fi
if [ ! -f "$SERVICE_PLIST" ]; then
  ensure_helper
  log "launching frontend before service start"
  open -a AnyDesk >/dev/null 2>&1 || true
  sleep 8
  try_cmd start-service "$AD" --start-service
fi

# --- fallback: write the daemon plist ourselves ----------------------------
if [ ! -f "$SERVICE_PLIST" ]; then
  log "writing service plist manually"
  sudo -n tee "$SERVICE_PLIST" >/dev/null <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL_SERVICE</string>
	<key>ProgramArguments</key>
	<array>
		<string>$AD</string>
		<string>--service</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>MachServices</key>
	<dict>
		<key>$LABEL_SERVICE</key>
		<true/>
	</dict>
	<key>StandardOutPath</key>
	<string>/tmp/anydesk-service.out</string>
	<key>StandardErrorPath</key>
	<string>/tmp/anydesk-service.err</string>
</dict>
</plist>
PLIST
  sudo -n chown root:wheel "$SERVICE_PLIST"
  sudo -n chmod 644 "$SERVICE_PLIST"
fi

log "service plist:"
sudo -n plutil -p "$SERVICE_PLIST" 2>&1 | sed -n '1,30p' || true

# load/restart it and wait until launchd says it is running
sudo -n launchctl bootout "system/$LABEL_SERVICE" >/dev/null 2>&1 || true
sudo -n launchctl enable "system/$LABEL_SERVICE" >/dev/null 2>&1 || true
if ! out="$(sudo -n launchctl bootstrap system "$SERVICE_PLIST" 2>&1)"; then
  log "service bootstrap: $out"
fi
sudo -n launchctl kickstart -k "system/$LABEL_SERVICE" >/dev/null 2>&1 || true

service_running=0
for _ in $(seq 1 30); do
  # shellcheck disable=SC2024 # the redirect is deliberately unprivileged
  if sudo -n launchctl print "system/$LABEL_SERVICE" >/tmp/ad-svc.txt 2>&1 \
     && grep -q 'state = running' /tmp/ad-svc.txt; then
    service_running=1
    break
  fi
  sleep 2
done
if [ "$service_running" = "1" ]; then
  log "service running"
else
  log "service not running"
  sed -n '1,40p' /tmp/ad-svc.txt 2>/dev/null || true
fi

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

# give the service a moment to create /etc/anydesk before talking to it
for _ in $(seq 1 15); do
  [ -d /etc/anydesk ] && break
  sleep 2
done

log "setting password"
try_pw "sudo+stdin" \
  sh -c 'printf "%s\n" "$1" | sudo -n env HOME=/var/root "$2" --set-password' _ "$pw" "$AD" || true
if [ "$pw_ok" != "1" ]; then
  try_pw "sudo+argv" sudo -n env HOME=/var/root "$AD" --set-password "$pw" || true
fi

# success is judged by the stored hash, not by an exit code
if sudo -n grep -qE '^ad\.anynet\.pwd_hash=.+' /etc/anydesk/service.conf 2>/dev/null; then
  log "password hash present in /etc/anydesk/service.conf"
  pw_ok=1
elif sudo -n grep -qE '^ad\.anynet\.pwd_hash=.+' /etc/anydesk/system.conf 2>/dev/null; then
  log "password hash present in /etc/anydesk/system.conf"
  pw_ok=1
elif grep -qE '^ad\.anynet\.pwd_hash=.+' "$HOME/.anydesk/service.conf" 2>/dev/null; then
  log "password hash present in ~/.anydesk/service.conf (portable)"
  pw_ok=1
else
  log "no password hash found"
fi

if [ "$pw_ok" != "1" ]; then
  log "diagnostics:"
  sed -n '1,40p' /tmp/ad-svc.txt 2>/dev/null || true
  sudo -n launchctl print-disabled system 2>&1 | grep -i anydesk || true
  sudo -n ls -la /Library/LaunchDaemons 2>&1 | grep -i anydesk || true
  sudo -n ls -la /etc/anydesk 2>&1 | sed -n '1,12p' || true
  pgrep -laf AnyDesk || true
  sudo -n tail -n 15 /tmp/anydesk-service.err 2>/dev/null || true
  sudo -n tail -n 15 /var/log/com.philandro.anydesk.service.trace 2>/dev/null || true
fi

# --- frontend + id ---------------------------------------------------------
log "launching frontend"
open -a AnyDesk >/dev/null 2>&1 || true
for _ in $(seq 1 15); do
  pgrep -x AnyDesk >/dev/null && break
  sleep 2
done

if [ -n "${ANYDESK_ALIAS:-}" ]; then
  sudo -n env HOME=/var/root "$AD" --set-alias "$ANYDESK_ALIAS" >/dev/null 2>&1 || true
fi

log "fetching id"
id=""
for i in $(seq 1 45); do
  id="$(sudo -n env HOME=/var/root "$AD" --get-id 2>/dev/null | head -1 | tr -d ' \r' || true)"
  if [ -z "$id" ] || [ "$id" = "0" ]; then
    id="$("$AD" --get-id 2>/dev/null | head -1 | tr -d ' \r' || true)"
  fi
  if [ -n "$id" ] && [ "$id" != "0" ]; then
    break
  fi
  if [ "$i" = "15" ]; then
    log "still no id; re-opening frontend"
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
