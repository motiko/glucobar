#!/usr/bin/env bash
# Switches the running GlucoBar between a local development build and the installed one.
#
#   scripts/dev-app.sh dev         build the working tree (signed like a release) and run it
#   scripts/dev-app.sh installed   quit the dev build and run /Applications/GlucoBar.app
#   scripts/dev-app.sh status      which GlucoBar is running, and the installed version
#
# The dev build is signed with the Developer ID certificate and the provisioning profile in
# Config/, so it reads the same iCloud Keychain secrets as the installed app: no sign-in
# needed. An ad-hoc build can't, and shows "A required entitlement isn't present".
# Only one GlucoBar runs at a time; alarms are off for the few seconds of the switch.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
INSTALLED=/Applications/GlucoBar.app
DERIVED=build/dev
DEV_APP="$ROOT/$DERIVED/Build/Products/Debug/GlucoBar.app"
die() { echo "error: $*" >&2; exit 1; }

quit_running() {
  pgrep -x GlucoBar >/dev/null || return 0
  osascript -e 'quit app "GlucoBar"' >/dev/null 2>&1 || true
  for _ in {1..20}; do pgrep -x GlucoBar >/dev/null || return 0; sleep 0.25; done
  pkill -x GlucoBar || true
}

running() { pgrep -fl 'GlucoBar.app/Contents/MacOS/GlucoBar' || echo "GlucoBar is not running"; }

case ${1:-} in
  dev)
    IDENTITY=$(security find-identity -v -p codesigning | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"' || true)
    [[ -n $IDENTITY ]] || die "no Developer ID Application certificate in the keychain"
    PROFILE=Config/GlucoBar_Developer_ID.provisionprofile
    PROFILE_UUID=$(security cms -D -i "$PROFILE" | plutil -extract UUID raw -o - -)
    PROFILES_DIR="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
    mkdir -p "$PROFILES_DIR"
    cp "$PROFILE" "$PROFILES_DIR/$PROFILE_UUID.provisionprofile"
    xcodegen generate --quiet
    xcodebuild -project GlucoBar.xcodeproj -scheme GlucoBar -configuration Debug \
      -derivedDataPath "$DERIVED" \
      CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" DEVELOPMENT_TEAM=RWNFPY7RQK \
      PROVISIONING_PROFILE_SPECIFIER="$PROFILE_UUID" CODE_SIGN_ENTITLEMENTS=App/GlucoBar.entitlements \
      CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
      build -quiet
    quit_running
    open "$DEV_APP"
    sleep 2
    running
    ;;
  installed)
    [[ -d $INSTALLED ]] || die "$INSTALLED not found; brew install motiko/tap/glucobar"
    quit_running
    open "$INSTALLED"
    sleep 2
    running
    echo "installed version: $(defaults read "$INSTALLED/Contents/Info" CFBundleShortVersionString)"
    ;;
  status)
    running
    [[ -d $INSTALLED ]] && echo "installed version: $(defaults read "$INSTALLED/Contents/Info" CFBundleShortVersionString)"
    ;;
  *)
    die "usage: scripts/dev-app.sh dev|installed|status"
    ;;
esac
