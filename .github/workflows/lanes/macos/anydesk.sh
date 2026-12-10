#!/bin/bash
# Redirects below intentionally target /tmp files owned by the runner; sudo
# does not need to own the redirect target.
# shellcheck disable=SC2024
# Step 2: install AnyDesk the same way the official macOS installer does.
#
# The official install is three launchd jobs plus two config files:
#
#   /Library/LaunchDaemons/com.philandro.anydesk.Helper.plist    (SMJobBless helper)
#   /Library/LaunchDaemons/com.philandro.anydesk.service.plist   (root network service)
#   /Library/LaunchAgents/com.philandro.anydesk.Frontend.plist   (per-user --control agent)
#   /etc/anydesk/service.conf                                    (id + password hash)
#
# The service plist and the agent plist below are byte-for-byte the templates
# the signed helper writes (decoded from com.philandro.anydesk.Helper):
#   service: Label, Disabled=false, RunAtLoad=true, KeepAlive=false,
#            LaunchOnlyOnce=true, UserName=root, ProgramArguments=[exe,--service]
#   agent:   same flags, LimitLoadToSessionType=Aqua, ProgramArguments=[exe,--control]
#
# Portable mode (app dragged out of the dmg) has no service, so --set-password
# answers "Could not connect to the anydesk service" and --get-id returns a
# throw-away portable id. We therefore only trust ids that come from the
# service config, and we never print a portable id in the banner.
#
# Env: ANYDESK_PASSWORD (optional), ANYDESK_ALIAS, ANYDESK_GRANT_TCC,
#      TAILSCALE_IP, HUB_URL, HUB_TOKEN
set -euo pipefail
log() { printf '[anydesk] %s\n' "$*"; }

APP=/Applications/AnyDesk.app
AD=$APP/Contents/MacOS/AnyDesk
BUNDLE_ID=com.philandro.anydesk
SERVICE_LABEL=$BUNDLE_ID.service
AGENT_LABEL=$BUNDLE_ID.Frontend
HELPER_LABEL=$BUNDLE_ID.Helper
SERVICE_PLIST=/Library/LaunchDaemons/$SERVICE_LABEL.plist
AGENT_PLIST=/Library/LaunchAgents/$AGENT_LABEL.plist
HELPER_PLIST=/Library/LaunchDaemons/$HELPER_LABEL.plist
HELPER_DST=/Library/PrivilegedHelperTools/$HELPER_LABEL

if ! sudo -n true 2>/dev/null; then
  log "passwordless sudo is not available"
  exit 1
fi

# --- console user ----------------------------------------------------------
CONSOLE_USER="$(stat -f %Su /dev/console 2>/dev/null || true)"
case "$CONSOLE_USER" in
  ''|root|loginwindow) CONSOLE_USER="${SUDO_USER:-runner}" ;;
esac
if ! id -u "$CONSOLE_USER" >/dev/null 2>&1; then
  CONSOLE_USER=runner
fi
CONSOLE_UID="$(id -u "$CONSOLE_USER" 2>/dev/null || echo 501)"
USER_HOME="$(dscl . -read "/Users/$CONSOLE_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || true)"
[ -n "$USER_HOME" ] || USER_HOME="/Users/$CONSOLE_USER"
log "console user: $CONSOLE_USER (uid $CONSOLE_UID, home $USER_HOME)"

# --- install app -----------------------------------------------------------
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
  sudo -n rm -rf "$APP"
  sudo -n ditto "$src" "$APP"
  hdiutil detach "$mp" >/dev/null 2>&1 || true
  log "copied to /Applications"
  sudo -n xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
fi

"$AD" --version 2>/dev/null | head -1 | sed 's/^/[anydesk] client /' || true

# register the bundle so TCC / LaunchServices can resolve com.philandro.anydesk
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
[ -x "$LSREGISTER" ] && "$LSREGISTER" -f "$APP" >/dev/null 2>&1 || true

# stale portable state and any preinstalled service config make the CLI answer
# for the wrong profile, so start from a clean AnyDesk state
sudo -n rm -rf /var/root/.anydesk "$USER_HOME/.anydesk" /etc/anydesk 2>/dev/null || true

# Run a command with a hard timeout. A runner-owned child can be killed
# directly; a sudo child cannot, so root CLI calls go through perl's alarm(2),
# which survives exec and kills the real process.
run_capped() {
  local secs="$1"
  shift
  "$@" &
  local p=$!
  local i=0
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

run_root() {
  local secs="$1"
  shift
  if [ -x /usr/bin/perl ]; then
    sudo -n /usr/bin/perl -e 'alarm shift; exec @ARGV' "$secs" "$@"
  else
    sudo -n "$@"
  fi
}

# --- best-effort macOS privacy grants --------------------------------------
# The hosted image already grants Screen Recording / Accessibility to
# /bin/bash and osascript, but not to AnyDesk. Screen capture is checked in the
# user session (frontend --control agent) and the root service may preflight it
# too, so seed both the user and system TCC databases.
#
# Rows use csreq=NULL on purpose: `csreq -t` emits requirement *text*, not the
# binary SecRequirement blob TCC expects, and a mismatched blob makes tccd
# ignore an otherwise valid allow row.
grant_tcc() {
  TCC_STATE="skipped"
  TCC_ROWS=0
  TCC_SYS="n/a"
  db="$USER_HOME/Library/Application Support/com.apple.TCC/TCC.db"
  if [ ! -f "$db" ]; then
    log "TCC: user db not found at $db"
    TCC_STATE="db-missing"
    return 0
  fi
  if ! command -v sqlite3 >/dev/null 2>&1; then
    log "TCC: sqlite3 not found"
    TCC_STATE="no-sqlite"
    return 0
  fi

  cp "$db" "$db.ad-bak" 2>/dev/null || true

  now="$(date +%s)"
  sql="
    DELETE FROM access WHERE client IN ('$BUNDLE_ID','$APP','$AD');
    INSERT INTO access (
      service, client, client_type, auth_value, auth_reason, auth_version,
      csreq, policy_id, indirect_object_identifier_type,
      indirect_object_identifier, indirect_object_code_identity, flags,
      last_modified, pid, pid_version, boot_uuid, last_reminded
    ) VALUES
      ('kTCCServiceScreenCapture','$BUNDLE_ID',0,2,4,1,NULL,NULL,0,'UNUSED',NULL,0,$now,NULL,NULL,'UNUSED',$now),
      ('kTCCServiceAccessibility','$BUNDLE_ID',0,2,4,1,NULL,NULL,0,'UNUSED',NULL,0,$now,NULL,NULL,'UNUSED',$now),
      ('kTCCServicePostEvent','$BUNDLE_ID',0,2,4,1,NULL,NULL,0,'UNUSED',NULL,0,$now,NULL,NULL,'UNUSED',$now),
      ('kTCCServiceScreenCapture','$APP',1,2,4,1,NULL,NULL,0,'UNUSED',NULL,0,$now,NULL,NULL,'UNUSED',$now),
      ('kTCCServiceAccessibility','$APP',1,2,4,1,NULL,NULL,0,'UNUSED',NULL,0,$now,NULL,NULL,'UNUSED',$now),
      ('kTCCServiceScreenCapture','$AD',1,2,4,1,NULL,NULL,0,'UNUSED',NULL,0,$now,NULL,NULL,'UNUSED',$now),
      ('kTCCServiceAccessibility','$AD',1,2,4,1,NULL,NULL,0,'UNUSED',NULL,0,$now,NULL,NULL,'UNUSED',$now);
  "
  if sqlite3 "$db" "$sql" 2>/tmp/ad-tcc.err; then
    TCC_STATE="granted"
    TCC_ROWS="$(sqlite3 "$db" "SELECT count(*) FROM access WHERE client IN ('$BUNDLE_ID','$APP','$AD');" 2>/dev/null || echo 0)"
    log "TCC: granted screen capture / accessibility / post-event (user db, rows=$TCC_ROWS)"
  else
    log "TCC: sqlite insert failed: $(head -1 /tmp/ad-tcc.err 2>/dev/null || true)"
    TCC_STATE="sqlite-failed"
  fi

  # The root --service process checks TCC against the system database.
  sysdb="/Library/Application Support/com.apple.TCC/TCC.db"
  if sudo -n test -f "$sysdb" 2>/dev/null; then
    if sudo -n sqlite3 "$sysdb" "$sql" 2>/tmp/ad-tcc-sys.err; then
      TCC_SYS="granted"
      log "TCC: system db updated"
    else
      TCC_SYS="failed"
      log "TCC: system db write failed: $(head -1 /tmp/ad-tcc-sys.err 2>/dev/null || true)"
    fi
  else
    TCC_SYS="missing"
    log "TCC: system db not found at $sysdb"
  fi

  approvals="$USER_HOME/Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals.plist"
  mkdir -p "$(dirname "$approvals")" 2>/dev/null || true
  for key in "$AD" "$BUNDLE_ID" "$APP"; do
    defaults write "$approvals" "$key" -date "3024-01-01 00:00:00 +0000" 2>/dev/null || true
  done
  killall cfprefsd 2>/dev/null || true
  sudo -n launchctl kickstart -k system/com.apple.tccd 2>/dev/null || true
  launchctl kickstart -k "gui/$CONSOLE_UID/com.apple.tccd" 2>/dev/null \
    || sudo -n launchctl asuser "$CONSOLE_UID" launchctl kickstart -k "gui/$CONSOLE_UID/com.apple.tccd" 2>/dev/null \
    || true
  return 0
}

# --- helper (what SMJobBless would have created) ---------------------------
install_helper() {
  src="$APP/Contents/Library/LaunchServices/$HELPER_LABEL"
  if [ ! -x "$src" ]; then
    log "helper binary missing at $src"
    return 1
  fi
  log "installing privileged helper"
  sudo -n mkdir -p /Library/PrivilegedHelperTools
  sudo -n install -m 544 -o root -g wheel "$src" "$HELPER_DST"

  # SMJobBless writes Label + MachServices + the ProgramArguments for the
  # installed executable; without ProgramArguments the on-demand helper never
  # starts and AnyDesk cannot use it.
  sudo -n tee "$HELPER_PLIST" >/dev/null <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$HELPER_LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$HELPER_DST</string>
	</array>
	<key>MachServices</key>
	<dict>
		<key>$HELPER_LABEL</key>
		<true/>
	</dict>
</dict>
</plist>
PLIST
  sudo -n chown root:wheel "$HELPER_PLIST"
  sudo -n chmod 644 "$HELPER_PLIST"

  sudo -n launchctl bootout "system/$HELPER_LABEL" >/dev/null 2>&1 || true
  sudo -n launchctl bootstrap system "$HELPER_PLIST" >/tmp/ad-helper-boot.log 2>&1 || true
  for _ in $(seq 1 10); do
    if sudo -n launchctl print "system/$HELPER_LABEL" >/tmp/ad-helper.txt 2>&1; then
      log "helper loaded"
      return 0
    fi
    sleep 1
  done
  log "helper NOT loaded"
  sed -n '1,30p' /tmp/ad-helper.txt 2>/dev/null || true
  return 1
}

# --- root service ----------------------------------------------------------
install_service() {
  log "writing official service plist"
  sudo -n tee "$SERVICE_PLIST" >/dev/null <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$SERVICE_LABEL</string>
	<key>Disabled</key>
	<false/>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<false/>
	<key>LaunchOnlyOnce</key>
	<true/>
	<key>UserName</key>
	<string>root</string>
	<key>ProgramArguments</key>
	<array>
		<string>$AD</string>
		<string>--service</string>
	</array>
</dict>
</plist>
PLIST
  sudo -n chown root:wheel "$SERVICE_PLIST"
  sudo -n chmod 644 "$SERVICE_PLIST"

  sudo -n launchctl bootout "system/$SERVICE_LABEL" >/dev/null 2>&1 || true
  sudo -n launchctl enable "system/$SERVICE_LABEL" >/dev/null 2>&1 || true
  sudo -n launchctl bootstrap system "$SERVICE_PLIST" >/tmp/ad-service-boot.log 2>&1 || true

  for _ in $(seq 1 30); do
    sudo -n launchctl print "system/$SERVICE_LABEL" >/tmp/ad-service.txt 2>&1 || true
    if grep -q 'state = running' /tmp/ad-service.txt; then
      log "service running"
      return 0
    fi
    sleep 2
  done
  log "service NOT running"
  sed -n '1,60p' /tmp/ad-service.txt 2>/dev/null || true
  return 1
}

# --- per-user control agent ------------------------------------------------
install_agent() {
  log "writing official frontend/control agent plist"
  sudo -n tee "$AGENT_PLIST" >/dev/null <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$AGENT_LABEL</string>
	<key>Disabled</key>
	<false/>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<false/>
	<key>LaunchOnlyOnce</key>
	<true/>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>ProgramArguments</key>
	<array>
		<string>$AD</string>
		<string>--control</string>
	</array>
</dict>
</plist>
PLIST
  sudo -n chown root:wheel "$AGENT_PLIST"
  sudo -n chmod 644 "$AGENT_PLIST"

  sudo -n launchctl bootout "gui/$CONSOLE_UID/$AGENT_LABEL" >/dev/null 2>&1 || true
  sudo -n launchctl bootstrap "gui/$CONSOLE_UID" "$AGENT_PLIST" >/tmp/ad-agent-boot.log 2>&1 || true
  sudo -n launchctl enable "gui/$CONSOLE_UID/$AGENT_LABEL" >/dev/null 2>&1 || true

  for _ in $(seq 1 15); do
    if sudo -n launchctl print "gui/$CONSOLE_UID/$AGENT_LABEL" >/tmp/ad-agent.txt 2>&1; then
      log "control agent loaded"
      return 0
    fi
    sleep 1
  done
  log "control agent NOT loaded"
  sed -n '1,40p' /tmp/ad-agent.txt 2>/dev/null || true
  return 1
}

# --- config helpers --------------------------------------------------------
service_conf() {
  sudo -n cat /etc/anydesk/service.conf 2>/dev/null || true
}

service_conf_value() {
  local key="$1" val=""
  val="$(service_conf | sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" | head -1 | tr -d ' \r')"
  if [ -z "$val" ]; then
    val="$(sudo -n cat /etc/anydesk/system.conf 2>/dev/null \
      | sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" | head -1 | tr -d ' \r' || true)"
  fi
  printf '%s' "$val"
}

service_hash_present() {
  grep -qE '^[[:space:]]*ad\.anynet\.pwd_hash=.+' < <(service_conf) && return 0
  sudo -n grep -qE '^[[:space:]]*ad\.anynet\.pwd_hash=.+' /etc/anydesk/system.conf 2>/dev/null
}

portable_hash_present() {
  sudo -n grep -qE '^[[:space:]]*ad\.anynet\.pwd_hash=.+' /var/root/.anydesk/service.conf 2>/dev/null && return 0
  grep -qE '^[[:space:]]*ad\.anynet\.pwd_hash=.+' "$USER_HOME/.anydesk/service.conf" 2>/dev/null
}

show_conf() {
  log "service.conf (non-secret keys):"
  service_conf | grep -E '^[[:space:]]*ad\.(anynet\.(id|alias|relay\.(state|fatal_result|error|type)|last_relay|listen_socket|conn_addrs|direct|keepalive|boot_addrs)|service\.remove_at_start)=' || true
  if sudo -n test -f /etc/anydesk/system.conf 2>/dev/null; then
    log "system.conf (non-secret keys):"
    sudo -n cat /etc/anydesk/system.conf 2>/dev/null \
      | grep -E '^[[:space:]]*ad\.(anynet\.(id|alias|relay\.(state|fatal_result|error|type)|last_relay|listen_socket|conn_addrs|direct|keepalive|boot_addrs)|service\.remove_at_start)=' || true
  fi
  if service_hash_present; then
    log "password hash: present (service)"
  else
    log "password hash: MISSING (service)"
  fi
  if portable_hash_present; then
    log "password hash: also present in a portable profile"
  fi
}

show_job() {
  domain="$1"
  label="$2"
  sudo -n launchctl print "$domain/$label" >/tmp/ad-job.txt 2>&1 || true
  log "launchctl $domain/$label:"
  grep -E 'state =|pid =|last exit code|program =|arguments =|path =' /tmp/ad-job.txt | sed 's/^[[:space:]]*/  /' | head -20 || true
}

show_trace() {
  label="$1"
  file="/var/log/$label.trace"
  if sudo -n test -f "$file" 2>/dev/null; then
    log "trace $file (tail):"
    sudo -n tail -n 20 "$file" 2>/dev/null | sed 's/^/  /' || true
  fi
}

run_cli() {
  run_root 20 env HOME=/var/root "$AD" "$@"
}

# --- install order ---------------------------------------------------------
# Grant privacy access before any AnyDesk process starts, so the first capture
# does not cache a denial. Off by default: it touches TCC.db and is not needed
# to get the service online.
install_helper || log "continuing without the helper"
TCC_STATE="skipped"
TCC_ROWS=0
TCC_SYS="n/a"
if [ "${ANYDESK_GRANT_TCC:-0}" = "1" ]; then
  grant_tcc
else
  log "TCC grant skipped (set ANYDESK_GRANT_TCC=1 to try)"
fi
log "TCC state: $TCC_STATE (rows=$TCC_ROWS, system=$TCC_SYS)"
install_service || { show_job system "$SERVICE_LABEL"; exit 1; }

# wait for the service to create its global config
for _ in $(seq 1 30); do
  [ -d /etc/anydesk ] && break
  sleep 1
done

install_agent || log "continuing without the control agent"

# --- password --------------------------------------------------------------
pw="${ANYDESK_PASSWORD:-}"
if [ -z "$pw" ]; then
  pw="Hybrid$(openssl rand -hex 4)"
  log "generated password"
fi

log "setting password"
pw_ok=0
for i in $(seq 1 30); do
  printf '%s\n' "$pw" | run_root 20 env HOME=/var/root "$AD" --set-password \
    >/tmp/ad-setpw.log 2>&1 || true
  if service_hash_present; then
    log "password set (service hash present, attempt $i)"
    pw_ok=1
    break
  fi
  if [ "$i" = "1" ] || [ "$((i % 5))" = "0" ]; then
    log "set-password attempt $i: $(head -1 /tmp/ad-setpw.log 2>/dev/null || true)"
  fi
  sleep 2
done

if [ "$pw_ok" != "1" ]; then
  log "could not set the service password"
  if portable_hash_present; then
    log "the hash landed in a portable profile, not in the service config"
  fi
  show_conf
  show_job system "$SERVICE_LABEL"
  show_trace "$SERVICE_LABEL"
  show_trace "$HELPER_LABEL"
  pgrep -laf AnyDesk 2>/dev/null || true
  exit 1
fi

# --- id --------------------------------------------------------------------
if [ -n "${ANYDESK_ALIAS:-}" ]; then
  run_cli --set-alias "$ANYDESK_ALIAS" >/dev/null 2>&1 || true
fi

service_id=""
for i in $(seq 1 60); do
  service_id="$(service_conf_value ad.anynet.id)"
  if [ -n "$service_id" ] && [ "$service_id" != "0" ]; then
    break
  fi
  service_id=""
  sleep 2
done

cli_service_id="$(run_cli --get-id 2>/dev/null | head -1 | tr -d ' \r' || true)"
cli_user_id="$(run_capped 20 "$AD" --get-id 2>/dev/null | head -1 | tr -d ' \r' || true)"

if [ -z "$service_id" ] && service_hash_present; then
  service_id="$cli_service_id"
fi

case "$service_id" in
  ''|0|*[!0-9]*)
    log "no valid service id (service='$service_id' cli_root='$cli_service_id' cli_user='$cli_user_id')"
    show_conf
    show_job system "$SERVICE_LABEL"
    show_trace "$SERVICE_LABEL"
    pgrep -laf AnyDesk 2>/dev/null || true
    exit 1
    ;;
esac

log "service id: $service_id"
log "cli id as root: ${cli_service_id:-none}"
log "cli id as user: ${cli_user_id:-none} (portable, not published)"
echo "::notice title=AnyDesk id::$service_id"

# --- online status ---------------------------------------------------------
root_status=""
for i in $(seq 1 30); do
  root_status="$(run_cli --get-status 2>/dev/null | head -1 | tr -d '\r' || true)"
  case "$root_status" in
    *[Oo]nline*|*[Cc]onnected*|*[Rr]eady*) break ;;
  esac
  sleep 2
done
[ -n "$root_status" ] || root_status=unknown
status="$root_status"

# The root CLI and the console-user CLI can see different instances. Log both,
# and trust an online answer from either one.
user_status="$(run_capped 20 "$AD" --get-status 2>/dev/null | head -1 | tr -d '\r' || true)"
if grep -qiE 'online|connected|ready' <<< "$user_status"; then
  status="$user_status"
fi

relay_state="$(service_conf_value ad.anynet.relay.state)"
relay_result="$(service_conf_value ad.anynet.relay.fatal_result)"
relay_error="$(service_conf_value ad.anynet.relay.error)"
last_relay="$(service_conf_value ad.anynet.last_relay)"
listen_socket="$(service_conf_value ad.anynet.listen_socket)"

log "status (root): ${root_status}"
log "status (user): ${user_status:-none}"
log "relay state: ${relay_state:-unknown}"
log "relay fatal result: ${relay_result:-none}"
log "relay error: ${relay_error:-none}"
log "last relay: ${last_relay:-unknown}"
log "listen socket: ${listen_socket:-unknown}"

# AnyDesk reports network close reasons as anynet_closed / anynet_closed_api /
# anynet_closed_user. If we see one, dump the evidence instead of a green banner.
case "$status $relay_state" in
  *anynet_closed*|*anynet_disconnected*|*offline*|*OFFLINE*)
    log "WARNING: the service is not online"
    show_conf
    show_job system "$SERVICE_LABEL"
    show_job gui/$CONSOLE_UID "$AGENT_LABEL"
    show_trace "$SERVICE_LABEL"
    show_trace "$AGENT_LABEL"
    show_trace "$HELPER_LABEL"
    pgrep -laf AnyDesk 2>/dev/null || true
    ;;
esac

# reachability of the AnyDesk bootstrap host (does not depend on the id)
if command -v nc >/dev/null 2>&1; then
  if nc -z -G 5 boot.net.anydesk.com 443 >/dev/null 2>&1; then
    log "boot.net.anydesk.com:443 reachable"
  else
    log "boot.net.anydesk.com:443 NOT reachable"
  fi
fi

# tccd may prune rows it considers invalid when it reloads the database, so
# report the count again after the service/agent have started.
if [ "${ANYDESK_GRANT_TCC:-0}" = "1" ] && [ -f "$USER_HOME/Library/Application Support/com.apple.TCC/TCC.db" ]; then
  late_rows="$(sqlite3 "$USER_HOME/Library/Application Support/com.apple.TCC/TCC.db" \
    "SELECT count(*) FROM access WHERE client IN ('$BUNDLE_ID','$APP','$AD');" 2>/dev/null || true)"
  if [ -n "$late_rows" ]; then
    TCC_ROWS="$late_rows"
    log "TCC rows after startup: $TCC_ROWS"
  fi
fi

# --- export ----------------------------------------------------------------
if [ -n "${GITHUB_ENV:-}" ]; then
  {
    echo "ANYDESK_ID=$service_id"
    echo "ANYDESK_PW=$pw"
    echo "ANYDESK_STATUS=$status"
    echo "ANYDESK_RELAY_STATE=${relay_state:-unknown}"
    echo "ANYDESK_SERVICE_ID=$service_id"
    echo "ANYDESK_TCC_STATE=$TCC_STATE"
    echo "ANYDESK_TCC_ROWS=$TCC_ROWS"
    echo "ANYDESK_TCC_SYS=$TCC_SYS"
  } >> "$GITHUB_ENV"
fi
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### macOS lane"
    echo ""
    echo "| field | value |"
    echo "|---|---|"
    echo "| anydesk id | \`$service_id\` |"
    echo "| status | \`$status\` |"
    echo "| relay state | \`${relay_state:-unknown}\` |"
    echo "| tcc | \`$TCC_STATE\` (rows=$TCC_ROWS, system=$TCC_SYS) |"
    echo "| password | \`$pw\` |"
    echo "| alias | ${ANYDESK_ALIAS:--} |"
    echo "| tailscale | ${TAILSCALE_IP:--} |"
  } >> "$GITHUB_STEP_SUMMARY"
fi

if [ -n "${HUB_URL:-}" ] && [ -n "${HUB_TOKEN:-}" ]; then
  bash "${GITHUB_WORKSPACE:-.}/.github/workflows/scripts/report.sh" \
    macos "$service_id" "${TAILSCALE_IP:-}" "$(hostname)" || log "hub report failed"
fi

log "========================================"
log "ANYDESK READY"
log "ID: $service_id"
log "Password: $pw"
log "Status: $status"
log "Relay: ${relay_state:-unknown}"
log "TCC: $TCC_STATE (rows=$TCC_ROWS, system=$TCC_SYS)"
log "Tailscale: ${TAILSCALE_IP:--}"
log "========================================"

log "done: id=$service_id status=$status relay=${relay_state:-unknown}"
