# .github/workflows/lanes/macos/anydesk.sh  (full replacement)
#!/bin/bash
# Step 2: install anydesk, set password, read id. Launch via `open` (GUI
# session); no `--install` — on macOS that flag runs the app in the foreground
# and never returns. Password is fed on stdin with sudo, per the macOS CLI docs.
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

pw="${ANYDESK_PASSWORD:-}"
if [ -z "$pw" ]; then
  pw="Hybrid$(openssl rand -hex 4)"
  log "generated password"
fi

pw_ok=0
# macOS CLI reads the password from stdin and needs admin rights:
#   echo <password> | sudo AnyDesk --set-password
log "setting password"
for _ in $(seq 1 5); do
  if printf '%s\n' "$pw" | sudo -n "$AD" --set-password >/dev/null 2>&1; then
    log "password set"
    pw_ok=1
    break
  fi
  sleep 3
done
if [ "$pw_ok" != "1" ]; then
  log "sudo attempt failed; retrying without sudo"
  for _ in $(seq 1 3); do
    if printf '%s\n' "$pw" | "$AD" --set-password >/dev/null 2>&1; then
      log "password set (no sudo)"
      pw_ok=1
      break
    fi
    sleep 3
  done
fi
if [ "$pw_ok" != "1" ]; then
  log "password NOT set — session must be accepted on the host side"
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
