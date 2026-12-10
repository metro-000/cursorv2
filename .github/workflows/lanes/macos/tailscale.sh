#!/bin/bash
# Step 1: install + connect tailscale. Interactive login link when no authkey.
set -euo pipefail
log() { printf '[tailscale] %s\n' "$*"; }

host="${TAILSCALE_HOSTNAME:-gh-runner-${GITHUB_RUN_ID:-local}}"

if ! command -v tailscale >/dev/null; then
  log "brew install tailscale"
  brew install tailscale
fi

sudo brew services start tailscale >/dev/null 2>&1 || true
for _ in $(seq 1 15); do
  tailscale status >/dev/null 2>&1 && break
  sleep 2
done

up=0

if [ -n "${TAILSCALE_AUTHKEY:-}" ]; then
  log "joining with authkey"
  if sudo tailscale up --authkey="$TAILSCALE_AUTHKEY" --hostname="$host"; then
    up=1
  fi
else
  login_log=/tmp/tailscale-login.log
  : > "$login_log"
  # redirect is intentionally opened by the runner user, not root
  # shellcheck disable=SC2024
  sudo tailscale up --hostname="$host" >"$login_log" 2>&1 &
  pid=$!

  url=""
  for _ in $(seq 1 60); do
    url="$(grep -oE 'https://login\.tailscale\.com/[A-Za-z0-9/_-]+' "$login_log" | head -1 || true)"
    [ -n "$url" ] && break
    sleep 2
  done

  if [ -n "$url" ]; then
    printf '\nTo authenticate, visit:\n\n\t%s\n\n' "$url"
    echo "::notice title=Tailscale login::$url"
  else
    log "no login url; tail $login_log"
    cat "$login_log" || true
  fi

  for _ in $(seq 1 75); do
    state="$(tailscale status --json 2>/dev/null | grep -o '"BackendState": *"[^"]*"' | head -1 || true)"
    case "$state" in
      *Running*) up=1; break ;;
    esac
    sleep 4
  done

  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
fi

if [ "$up" = "1" ]; then
  log "Success."
  # Tailscale's DNS proxy can break macOS GUI resolvers (Safari) while CLI
  # tools still work. Keep the system resolver untouched; use the tailnet IP.
  sudo tailscale set --accept-dns=false 2>/dev/null || true
  log "accept-dns=false"
else
  log "tailnet not authenticated; continuing"
fi

ip="$(tailscale ip -4 2>/dev/null | head -1 || true)"
if [ -n "${GITHUB_ENV:-}" ]; then
  echo "TAILSCALE_IP=$ip" >> "$GITHUB_ENV"
fi
log "ip=${ip:-none}"
