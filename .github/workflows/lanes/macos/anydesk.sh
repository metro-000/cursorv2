# .github/workflows/lanes/macos/anydesk.sh
#!/bin/bash
# Step 2: install anydesk, set password, read id. Generated password when the
# ANYDESK_PASSWORD secret is empty, exported for the keepalive banner.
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
  xattr -dr com.apple.quarantine /Applications/AnyDesk.app 2>/dev/null || true
fi

log "installing"
"$AD" --install >/dev/null 2>&1 || true
open -a AnyDesk 2>/dev/null || true
sleep 10

pw="${ANYDESK_PASSWORD:-}"
if [ -z "$pw" ]; then
  pw="Hybrid$(openssl rand -hex 4)"
  log "generated password"
fi
if "$AD" --set-password "$pw" >/dev/null 2>&1; then
  log "password set"
else
  log "set-password failed"
fi

if [ -n "${ANYDESK_ALIAS:-}" ]; then
  "$AD" --set-alias "$ANYDESK_ALIAS" >/dev/null 2>&1 || true
fi

log "fetching id"
id=""
for _ in $(seq 1 30); do
  id="$("$AD" --get-id 2>/dev/null | head -1 | tr -d ' \r')"
  [ -n "$id" ] && [ "$id" != "0" ] && break
  sleep 4
done
if [ -z "$id" ] || [ "$id" = "0" ]; then
  log "no id assigned"
  exit 1
fi
log "valid id found: $id"
echo "::notice title=AnyDesk id::$id"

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
