# lanes/macos/hosted.sh
#!/bin/bash
set -euo pipefail

log() { printf '[macos-lane] %s\n' "$*"; }
log "host: macOS $(sw_vers -productVersion) $(uname -m)"

id=""
ts_ip=""

# --- anydesk ---------------------------------------------------------------
AD=/Applications/AnyDesk.app/Contents/MacOS/AnyDesk
if [ ! -x "$AD" ]; then
  dmg="$(mktemp -d)/AnyDesk.dmg"
  curl -fsSL -o "$dmg" https://download.anydesk.com/anydesk.dmg
  mnt="$(hdiutil attach "$dmg" -nobrowse -quiet | awk 'END {print $NF}')"
  rm -rf /Applications/AnyDesk.app
  cp -R "$mnt/AnyDesk.app" /Applications/
  hdiutil detach "$mnt" -quiet || true
  xattr -dr com.apple.quarantine /Applications/AnyDesk.app 2>/dev/null || true
fi

"$AD" --install >/dev/null 2>&1 || true
open -a AnyDesk 2>/dev/null || true
sleep 10

if [ -n "${ANYDESK_PASSWORD:-}" ]; then
  "$AD" --set-password "$ANYDESK_PASSWORD" >/dev/null 2>&1 || log "set-password failed"
fi
if [ -n "${ANYDESK_ALIAS:-}" ]; then
  "$AD" --set-alias "$ANYDESK_ALIAS" >/dev/null 2>&1 || true
fi

for _ in $(seq 1 30); do
  id="$("$AD" --get-id 2>/dev/null | head -1 | tr -d ' \r')"
  [ -n "$id" ] && [ "$id" != "0" ] && break
  sleep 4
done
if [ -z "$id" ] || [ "$id" = "0" ]; then
  log "anydesk never assigned an id"
  exit 1
fi
log "anydesk id=$id"

# --- tailscale (optional) --------------------------------------------------
if [ -n "${TAILSCALE_AUTHKEY:-}" ]; then
  if ! command -v tailscale >/dev/null; then
    brew install tailscale >/dev/null 2>&1 || true
  fi
  if command -v tailscale >/dev/null; then
    sudo tailscaled install-system-daemon >/dev/null 2>&1 || true
    sudo tailscale up --authkey="$TAILSCALE_AUTHKEY" \
      --hostname="${TAILSCALE_HOSTNAME:-macos-lane}" >/dev/null 2>&1 || true
    ts_ip="$(tailscale ip -4 2>/dev/null | head -1 || true)"
    log "tailscale ip=${ts_ip:-none}"
  fi
fi

# --- publish ---------------------------------------------------------------
if [ -n "${GITHUB_ENV:-}" ]; then
  { echo "ANYDESK_ID=$id"; echo "TAILSCALE_IP=$ts_ip"; } >> "$GITHUB_ENV"
fi
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### macOS lane"
    echo ""
    echo "| field | value |"
    echo "|---|---|"
    echo "| anydesk id | \`$id\` |"
    echo "| alias | ${ANYDESK_ALIAS:-—} |"
    echo "| tailscale | ${ts_ip:-—} |"
    echo "| auth | secret ANYDESK_PASSWORD |"
  } >> "$GITHUB_STEP_SUMMARY"
fi

if [ -n "${HUB_URL:-}" ] && [ -n "${HUB_TOKEN:-}" ]; then
  bash scripts/report.sh macos "$id" "$ts_ip" "$(hostname)" || log "hub report failed"
fi

log "id=$id — first connection must approve Screen Recording + Accessibility"
