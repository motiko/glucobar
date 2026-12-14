#!/usr/bin/env bash
# Builds the GlucoBar Relay (docs/adr/0004) and installs it as a LaunchAgent on an always-on Mac.
#
# Usage:   scripts/relay-deploy.sh [host]          default host: peold (an SSH alias)
#          scripts/relay-deploy.sh [host] status   show whether it runs and its recent log
#
# The Relay keeps its own config.json, synced through CloudKit (docs/adr/0006; the first run
# seeds it from the old iCloud container file), and reads its secrets (LibreLinkUp password,
# relay.token, relay.apnsKey) from iCloud Keychain, so the host must be signed in to the same
# Apple Account with iCloud Keychain on, and stay logged in (a
# LaunchAgent runs in the user's session). Keep it awake: System Settings → Energy → "Prevent
# automatic sleeping when the display is off", or `sudo pmset -a sleep 0`.
set -euo pipefail

HOST=${1:-peold}
ACTION=${2:-deploy}
LABEL=dev.moti.glucobar.relay
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
die() { echo "error: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

if [[ $ACTION == status ]]; then
  ssh "$HOST" "launchctl print gui/\$(id -u)/$LABEL 2>/dev/null | grep -E 'state|pid|last exit' ;
    /usr/bin/log show --last 10m --predicate 'subsystem == \"$LABEL\"' --style compact | tail -15"
  exit 0
fi

step "Build (Developer ID + relay profile)"
IDENTITY=$(security find-identity -v -p codesigning | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"' || true)
[[ -n $IDENTITY ]] || die "no Developer ID Application certificate in the keychain"
PROFILE=Config/GlucoBar_Relay_Developer_ID.provisionprofile
PROFILE_UUID=$(security cms -D -i "$PROFILE" | plutil -extract UUID raw -o - -)
PROFILES_DIR="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
mkdir -p "$PROFILES_DIR"
cp "$PROFILE" "$PROFILES_DIR/$PROFILE_UUID.provisionprofile"
xcodegen generate --quiet
xcodebuild -project GlucoBar.xcodeproj -scheme GlucoBarRelay -configuration Release \
  -derivedDataPath build/relay \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" DEVELOPMENT_TEAM=RWNFPY7RQK \
  PROVISIONING_PROFILE_SPECIFIER="$PROFILE_UUID" CODE_SIGN_ENTITLEMENTS=Relay/GlucoBarRelay.entitlements \
  CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS=--timestamp \
  build -quiet
APP=build/relay/Build/Products/Release/GlucoBarRelay.app
codesign --verify --strict "$APP"

step "Copy to $HOST"
ssh -o ConnectTimeout=10 "$HOST" true || die "can't reach $HOST over SSH"
ssh "$HOST" 'mkdir -p ~/Applications ~/Library/LaunchAgents'
rsync -a --delete "$APP/" "$HOST:Applications/GlucoBarRelay.app/"

step "Install LaunchAgent $LABEL"
ssh "$HOST" "cat > ~/Library/LaunchAgents/$LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/Users/__USER__/Applications/GlucoBarRelay.app/Contents/MacOS/GlucoBarRelay</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>ThrottleInterval</key><integer>30</integer>
</dict>
</plist>
EOF
ssh "$HOST" "sed -i '' \"s|__USER__|\$(id -un)|\" ~/Library/LaunchAgents/$LABEL.plist
  launchctl bootout gui/\$(id -u)/$LABEL 2>/dev/null || true
  launchctl bootstrap gui/\$(id -u) ~/Library/LaunchAgents/$LABEL.plist"

step "Check"
sleep 8
ssh "$HOST" "curl -s -m 5 http://127.0.0.1:8787/health" || die "Relay not answering on $HOST"
echo "Relay running on $HOST. Logs: scripts/relay-deploy.sh $HOST status"
