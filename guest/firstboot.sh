#!/bin/bash
# First boot of the installed macOS, as root from a one-shot LaunchDaemon (written by stage2.sh).
# Applies system settings, installs and configures BlueBubbles and grants its privacy
# permissions. Reports progress to the host install server when it is up.
L="${IMESSAGE_BOX_DIR:-/Library/imessage-box}"
FIRSTBOOT_PLIST="${FIRSTBOOT_PLIST:-/Library/LaunchDaemons/com.imessagebox.firstboot.plist}"
# shellcheck source=/dev/null
[ -r "$L/box.env" ] && . "$L/box.env"
B="${REPORT_URL:-}"
r() { [ -n "$B" ] || return 0; curl -fsS -m 10 -G "$B/report" --data-urlencode "s=$1" --data-urlencode "m=${2:-}" >/dev/null 2>&1 || true; }
log() { echo "$(date '+%F %T') $*"; }
step() { log "$1 ${2:-}"; r "$1" "${2:-}"; }
# macOS lists only one spelling of a renamed zone (Asia/Calcutta, not Asia/Kolkata).
macos_timezone() {
  local zones=/usr/share/zoneinfo listed zone
  listed=$(systemsetup -listtimezones 2>/dev/null | sed -n 's/^ \{1,\}\([^ ]*\) *$/\1/p')
  if printf '%s\n' "$listed" | grep -Fxq -- "$1"; then echo "$1"; return 0; fi
  for zone in $listed; do
    cmp -s "$zones/$1" "$zones/$zone" && { echo "$zone"; return 0; }
  done
  return 1
}

if [ -f "$L/.done" ]; then
  if [ -n "$B" ]; then
    for _ in $(seq 1 "${FIRSTBOOT_NET_TRIES:-12}"); do
      curl -fsS -m 5 -o /dev/null "$B/report?s=net-up" && break
      sleep "${FIRSTBOOT_NET_SLEEP:-5}"
    done
  fi
  rm -f "$FIRSTBOOT_PLIST" "$L/bluebubbles.zip"
  step firstboot-done "already-done"
  exit 0
fi

for _ in $(seq 1 "${FIRSTBOOT_NET_TRIES:-60}"); do curl -fsS -m 5 -o /dev/null "$B/report?s=net-up" && break; sleep "${FIRSTBOOT_NET_SLEEP:-5}"; done
step firstboot-start "macOS $(sw_vers -productVersion) $(csrutil status 2>/dev/null | head -1)"

# --- system settings
scutil --set ComputerName "$VM_NAME"; scutil --set LocalHostName "$VM_NAME"; scutil --set HostName "$VM_NAME"
if [ -n "$GUEST_TZ" ]; then
  if tz=$(macos_timezone "$GUEST_TZ") && systemsetup -settimezone "$tz" >/dev/null 2>&1; then
    step timezone "$tz"
  else
    step timezone-error "macOS does not accept $GUEST_TZ"
  fi
fi
pmset -a sleep 0 displaysleep 0 disksleep 0 powernap 0 womp 1 autorestart 1
systemsetup -setcomputersleep Never >/dev/null 2>&1
systemsetup -setdisplaysleep Never >/dev/null 2>&1
softwareupdate --schedule off >/dev/null 2>&1
for k in AutomaticCheckEnabled AutomaticDownload AutomaticallyInstallMacOSUpdates ConfigDataInstall CriticalUpdateInstall; do
  defaults write /Library/Preferences/com.apple.SoftwareUpdate "$k" -bool false
done
launchctl enable system/com.openssh.sshd
launchctl load -w /System/Library/LaunchDaemons/ssh.plist 2>/dev/null
step system-settings "sleep off, updates off, ssh on"

# --- BlueBubbles app
APP=/Applications/BlueBubbles.app
if [ ! -d "$APP" ]; then
  rm -rf /tmp/bbx; mkdir -p /tmp/bbx
  if ! { ditto -x -k "$L/bluebubbles.zip" /tmp/bbx && ditto /tmp/bbx/BlueBubbles.app "$APP"; }; then
    step firstboot-error "BlueBubbles unzip failed"; exit 1
  fi
  rm -rf /tmp/bbx
  xattr -dr com.apple.quarantine "$APP"
fi
chown -R "$GUEST_USER:staff" "$APP"
step bluebubbles-installed "$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString)"

# --- wait for auto-login. The very first boot of a freshly installed macOS shows the login
# window even with kcpassword + autoLoginUser set (seen in testing); the next boot logs in.
# Once loginwindow has sat at console=root for 20 s, reboot immediately instead of waiting 2 min.
lw_ticks=0
for _ in $(seq 1 24); do
  [ "$(stat -f %Su /dev/console)" = "$GUEST_USER" ] && break
  if pgrep -x loginwindow >/dev/null 2>&1; then
    lw_ticks=$((lw_ticks + 1))
    [ "$lw_ticks" -ge 4 ] && break
  fi
  sleep 5
done
if [ "$(stat -f %Su /dev/console)" != "$GUEST_USER" ]; then
  n=$(cat "$L/.loginreboots" 2>/dev/null || echo 0)
  if [ "$n" -lt 2 ]; then
    echo $((n + 1)) > "$L/.loginreboots"
    step login-reboot "no auto-login yet (console: $(stat -f %Su /dev/console)); rebooting once"
    shutdown -r now
    exit 0
  fi
  step firstboot-error "auto-login did not happen after $n reboots (console: $(stat -f %Su /dev/console))"
  exit 1
fi
UID_N=$(id -u "$GUEST_USER")
HOME_D="/Users/$GUEST_USER"
au() { launchctl asuser "$UID_N" sudo -u "$GUEST_USER" "$@"; }
step logged-in "$GUEST_USER"
for _ in $(seq 1 15); do pgrep -u "$UID_N" -x Dock >/dev/null 2>&1 && break; sleep 1; done
sleep 3
pkill -f KeyboardSetupAssistant 2>/dev/null
au defaults -currentHost write com.apple.screensaver idleTime -int 0
au defaults write com.apple.screensaver askForPassword -int 0
# An app reopened after a restart runs outside its launch agent, so nothing restarts it after a crash.
au defaults write com.apple.loginwindow TALLogoutSavesState -bool false
au defaults write com.apple.loginwindow LoginwindowLaunchesRelaunchApps -bool false

# --- trim non-iMessage macOS background bloat (CPU, RAM and disk savings).
# Never touches imagent, imtransferagent, identityservicesd, apsd, cloudd, accountsd,
# akd, securityd, tccd, Contacts or Messages.
if [ "${TRIM_GUEST:-1}" = 1 ]; then
  mdutil -a -i off >/dev/null 2>&1 || true
  mdutil -a -E >/dev/null 2>&1 || true
  tmutil disable >/dev/null 2>&1 || true
  defaults write "/Library/Application Support/CrashReporter/DiagnosticMessagesHistory.plist" AutoSubmit -bool false 2>/dev/null || true
  au defaults write com.apple.universalaccess reduceTransparency -bool true
  au defaults write com.apple.universalaccess reduceMotion -bool true
  au defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false
  au defaults write NSGlobalDomain NSWindowResizeTime -float 0.001
  au defaults write com.apple.dock launchanim -bool false
  au defaults write com.apple.dock mineffect -string scale
  au defaults write com.apple.WindowManager StandardHideWidgets -bool true
  au defaults write com.apple.dock expose-animation-duration -float 0
  au defaults write com.apple.finder DisableAllAnimations -bool true
  au defaults write com.apple.desktopservices DSDontWriteNetworkStores -bool true
  au defaults write com.apple.assistant.support "Assistant Enabled" -bool false
  au defaults write com.apple.Siri StatusMenuVisible -bool false
  au defaults write com.apple.CrashReporter DialogType -string none
  for svc in \
    com.apple.photoanalysisd com.apple.mediaanalysisd com.apple.photolibraryd com.apple.cloudphotod \
    com.apple.assistantd com.apple.assistant_service com.apple.Siri.agent com.apple.siriknowledged \
    com.apple.suggestd com.apple.parsecd com.apple.parsec-fbf com.apple.triald \
    com.apple.knowledge-agent com.apple.biomeagent com.apple.ContextStoreAgent \
    com.apple.AirPlayUIAgent com.apple.gamed com.apple.homed \
    com.apple.newsd com.apple.tipsd com.apple.FollowUpUI com.apple.proactived \
    com.apple.routined com.apple.screensharing.agent com.apple.siriactionsd; do
    launchctl disable "gui/$UID_N/$svc" >/dev/null 2>&1 || true
    launchctl kill SIGTERM "gui/$UID_N/$svc" >/dev/null 2>&1 || true
  done
  for svc in \
    com.apple.analyticsd com.apple.osanalytics.osanalyticshelper com.apple.SubmitDiagInfo \
    com.apple.bluetoothd com.apple.locationd com.apple.backupd com.apple.backupd-helper \
    com.apple.AirPlayXPCHelper com.apple.audio.coreaudiod \
    com.apple.triald.system com.apple.biomed com.apple.PerfPowerServices; do
    launchctl disable "system/$svc" >/dev/null 2>&1 || true
    launchctl kill SIGTERM "system/$svc" >/dev/null 2>&1 || true
  done
  step guest-trimmed "Spotlight, Time Machine, animations and non-iMessage agents disabled"
fi

# --- BlueBubbles config: ~/bluebubbles.yml overrides the settings BlueBubbles stores itself.
BBCONF="$HOME_D/bluebubbles.yml"
PWFILE="$HOME_D/Library/Application Support/imessage-box-bb.pw"
umask 077
printf '%s' "$BB_PASSWORD" > "$PWFILE"
chown "$GUEST_USER:staff" "$PWFILE"; chmod 600 "$PWFILE"
papi=false
if [ "${PRIVATE_API:-1}" = 1 ] && csrutil status | grep -q disabled; then
  defaults write /Library/Preferences/com.apple.security.libraryvalidation.plist DisableLibraryValidation -bool true
  papi=true
  step private-api "enabled (DisableLibraryValidation=true)"
fi
if ! {
  printf 'password: %s\n' "$BB_PASSWORD"
  printf 'socket_port: 1234\n'
  printf 'enable_private_api: %s\n' "$papi"
  printf 'onboarding_complete: true\n'
  printf 'auto_start_method: login-item\n'
  if [ "${BEHIND_PROXY:-0}" = 1 ]; then printf 'trusted_proxies: 10.0.2.2\n'; fi
  if [ -n "${SERVER_URL:-}" ]; then
    printf 'connection_method: app.bluebubbles.proxy.dynamic-dns\n'
    printf 'app.bluebubbles.proxy.dynamic-dns.address: %s\n' "$SERVER_URL"
  fi
} > "$BBCONF.new"; then
  step firstboot-error "could not write $BBCONF"
  exit 1
fi
chown "$GUEST_USER:staff" "$BBCONF.new"; chmod 600 "$BBCONF.new"; mv "$BBCONF.new" "$BBCONF"
step bluebubbles-configured "url=${SERVER_URL:-not published}"

# --- BlueBubbles registers its own launch agent; the keepalive restarts it if the API stops answering
KA="$L/keepalive.sh"
cat > "$KA" <<'EOF'
#!/bin/bash
PW="$HOME/Library/Application Support/imessage-box-bb.pw"
MISS="/tmp/imessage-box-bb-miss"
LOCK="$HOME/Library/Application Support/imessage-box-update/lock"
updating() {
  [ -f "$LOCK/pid" ] && kill -0 "$(cat "$LOCK/pid")" 2>/dev/null
}
AGENT="gui/$(id -u)/com.BlueBubbles.BlueBubbles-Server.agent"
BOOT_GRACE_S=240
[ -r "$PW" ] || exit 0
booted=$(sysctl -n kern.boottime | sed 's/^{ sec = \([0-9]*\),.*/\1/')
[ $(($(date +%s) - booted)) -ge "$BOOT_GRACE_S" ] || exit 0
if curl -fsS -m 5 -G http://127.0.0.1:1234/api/v1/ping --data-urlencode "password@$PW" 2>/dev/null | grep -q pong; then
  rm -f "$MISS"
  exit 0
fi
n=$(cat "$MISS" 2>/dev/null || echo 0)
n=$((n + 1))
echo "$n" > "$MISS"
if [ "$n" -ge 3 ]; then
  rm -f "$MISS"
  updating && exit 0
  launchctl kickstart -k "$AGENT" 2>/dev/null && exit 0
  pkill -x BlueBubbles 2>/dev/null || true
  sleep 2
  updating && exit 0
  /usr/bin/open -g -a /Applications/BlueBubbles.app
fi
EOF
chown 0:0 "$KA"; chmod 755 "$KA"
# Make /Library/imessage-box traversable for the user keepalive script while keeping box.env mode 600 root-only.
chmod 711 "$L"

KALA="$HOME_D/Library/LaunchAgents/local.imessagebox.keepalive.plist"
cat > "$KALA" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>local.imessagebox.keepalive</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>/Library/imessage-box/keepalive.sh</string></array>
  <key>StartInterval</key><integer>60</integer>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict>
</plist>
EOF
chown "$GUEST_USER:staff" "$KALA"; chmod 644 "$KALA"

# --- privacy permissions (TCC). Needs SIP off; otherwise they are a VNC step (see README).
csreq_hex() {
  local req
  req=$(codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p')
  [ -n "$req" ] || return 1
  echo "$req" | csreq -r- -b /tmp/csreq.bin >/dev/null 2>&1 || return 1
  xxd -p /tmp/csreq.bin | tr -d '\n'
  rm -f /tmp/csreq.bin
}
tcc() { # DB SERVICE CLIENT CSREQ_HEX [TARGET_ID TARGET_CSREQ_HEX]
  local itype=NULL iid=UNUSED ireq=NULL
  if [ -n "${5:-}" ]; then itype=0; iid="$5"; ireq="X'$6'"; fi
  sqlite3 -cmd ".timeout 30000" "$1" "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, policy_id, indirect_object_identifier_type, indirect_object_identifier, indirect_object_code_identity, flags, last_modified) VALUES ('$2', '$3', 0, 2, 3, 1, X'$4', NULL, $itype, '$iid', $ireq, 0, CAST(strftime('%s','now') AS INTEGER));"
}
BBID=$(defaults read "$APP/Contents/Info.plist" CFBundleIdentifier)
BBREQ=$(csreq_hex "$APP")
MSGREQ=$(csreq_hex /System/Applications/Messages.app)
SYSDB="/Library/Application Support/com.apple.TCC/TCC.db"
USRDB="$HOME_D/Library/Application Support/com.apple.TCC/TCC.db"
for _ in $(seq 1 24); do [ -f "$USRDB" ] && break; sleep 5; done
tccok=1
if [ -n "$BBREQ" ] && csrutil status | grep -q disabled; then
  tcc "$SYSDB" kTCCServiceSystemPolicyAllFiles "$BBID" "$BBREQ" || tccok=0
  tcc "$USRDB" kTCCServiceAddressBook "$BBID" "$BBREQ" || tccok=0
  [ -n "$MSGREQ" ] && { tcc "$USRDB" kTCCServiceAppleEvents "$BBID" "$BBREQ" com.apple.MobileSMS "$MSGREQ" || tccok=0; }
  killall tccd 2>/dev/null
else
  tccok=0
fi
if [ "$tccok" = 1 ]; then
  step permissions "Full Disk Access, Contacts, Automation granted"
else
  step permissions-manual "grant BlueBubbles Full Disk Access over VNC (SIP: $(csrutil status | head -1))"
fi

# --- start BlueBubbles and check it answers
au open -g -a "$APP"
bb=down
for _ in $(seq 1 90); do
  curl -fsS -m 5 -G http://127.0.0.1:1234/api/v1/ping --data-urlencode "password@$PWFILE" 2>/dev/null | grep -q pong && { bb=up; break; }
  sleep 2
done
if pgrep -lf 'cloudflared|ngrok|zrok' >/dev/null; then
  step firstboot-error "a tunnel process is running"
  exit 1
fi
step bluebubbles "$bb"
if [ "$bb" != up ]; then
  step firstboot-error "BlueBubbles did not answer on 127.0.0.1:1234"
  exit 1
fi

# macOS starts a new launch agent only after a reboot, and rebooting mid-registration starts it over.
agent() { launchctl print "gui/$UID_N/com.BlueBubbles.BlueBubbles-Server.agent" 2>/dev/null; }
supervised() { [ "$(agent | awk '$1 == "pid" { print $3; exit }')" = "$(pgrep -x BlueBubbles)" ]; }
registered() { grep -q 'Registered to launch at login' "$HOME_D/Library/Logs/bluebubbles-server/main.log" 2>/dev/null; }
for _ in $(seq 1 450); do { registered || supervised; } && break; sleep 2; done
sleep 10
if ! supervised; then
  if [ ! -f "$L/.agentreboot" ]; then
    touch "$L/.agentreboot"
    step agent-reboot "rebooting once so macOS can start it"
    sleep 5
    shutdown -r now
    exit 0
  fi
  step firstboot-error "launchd does not supervise BlueBubbles"
  exit 1
fi
step agent-running "BlueBubbles starts at login and restarts after a crash"

touch "$L/.done"
rm -f "$FIRSTBOOT_PLIST" "$L/bluebubbles.zip"
step firstboot-done "bluebubbles=$bb"
