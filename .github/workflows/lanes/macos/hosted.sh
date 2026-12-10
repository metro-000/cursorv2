# .github/workflows/lanes/macos/hosted.sh  (full replacement)
#!/bin/bash
# Hosted macOS lane: tailscale + anydesk on the runner itself, punch out, report.
# Parity with the v1 windows lane: tailscale up -> anydesk install -> id ->
# password -> keepalive.
# Env: ANYDESK_PASSWORD (required), ANYDESK_ALIAS, TAILSCALE_AUTHKEY,
#      TAILSCALE_HOSTNAME, HUB_URL, HUB_TOKEN
set -euo pipefail

log() { printf '[macos-lane] %s\n' "$*"; }
now() { date +%s; }

log "host: macOS $(sw_vers -productVersion) $(uname -m)"

if [ -z "${ANYDESK_PASSWORD:-}" ]; then
  log "ANYDESK_PASSWORD is empty — no unattended access; set the repo secret"
  exit 1
fi

id=""
ts_ip=""

# --- tailscale -------------------------------------------------------------
if [ -n "${TAILSCALE_AUTHKEY:-}" ]; then
  t0=$(now)
  log "installing tailscale"
  if ! command -v tailscale >/dev/null; then
    brew install tailscale >/dev/null 2>&1 || log "brew install tailscale failed"
  fi
  if command -v tailscale >/dev/null; then
    sudo brew services start tailscale >/dev/null 2>&1 || log "tailscale service start failed"
    for _ in $(seq 1 15); do
      tailscale status >/dev/null 2>&1 && break
      sleep 2
    done
    sudo tailscale up --authkey="$TAILSCALE_AUTHKEY" \
      --hostname="${TAILSCALE_HOSTNAME:-macos-lane}" >/dev/null 2>&1 \
      || log "tailscale up failed"
    ts_ip="$(tailscale ip -4 2>/dev/null | head -1 || true)"
    tailscale status 2>/dev/null | head -3 || true
    log "tailscale ip=${ts_ip:-none} in $(( $(now) - t0 ))s"
  else
    log "tailscale cli not present, skipped"
  fi
else
  log "TAILSCALE_AUTHKEY empty, tailscale skipped"
fi

# --- anydesk ---------------------------------------------------------------
AD=/Applications/AnyDesk.app/Contents/MacOS/AnyDesk
if [ ! -x "$AD" ]; then
  tmp="$(mktemp -d)"
  dmg="$tmp/AnyDesk.dmg"
  mp="$tmp/mnt"
  mkdir -p "$mp"

  t0=$(now)
  log "downloading anydesk.dmg"
  curl -fL --connect-timeout 20 --max-time 600 --retry 3 --retry-delay 5 \
    -o "$dmg" https://download.anydesk.com/anydesk.dmg
  log "downloaded $(du -h "$dmg" | cut -f1) in $(( $(now) - t0 ))s"

  t0=$(now)
  log "mounting -> $mp"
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
  log "installed in $(( $(now) - t0 ))s"
  xattr -dr com.apple.quarantine /Applications/AnyDesk.app 2>/dev/null || true
fi

log "registering service"
"$AD" --install >/dev/null 2>&1 || true
open -a AnyDesk 2>/dev/null || true
sleep 10

log "setting password"
"$AD" --set-password "$ANYDESK_PASSWORD" >/dev/null 2>&1 || log "set-password failed"
if [ -n "${ANYDESK_ALIAS:-}" ]; then
  "$AD" --set-alias "$ANYDESK_ALIAS" >/dev/null 2>&1 || true
fi

log "waiting for id"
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
    echo "| user | runner |"
  } >> "$GITHUB_STEP_SUMMARY"
fi

if [ -n "${HUB_URL:-}" ] && [ -n "${HUB_TOKEN:-}" ]; then
  bash "${GITHUB_WORKSPACE:-.}/.github/workflows/scripts/report.sh" \
    macos "$id" "$ts_ip" "$(hostname)" || log "hub report failed"
fi

log "id=$id — first connection must approve Screen Recording + Accessibility"
