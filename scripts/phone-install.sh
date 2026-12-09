#!/usr/bin/env bash
# Builds the GlucoBar iPhone app (with the Watch app inside) and installs it on a connected,
# registered iPhone. The Watch app follows through the iPhone's Watch app (My Watch → GlucoBar →
# Install), or on its own with "Automatic App Install" on.
#
# Usage: scripts/phone-install.sh [device-name]     default: the first available iPhone
#
# The iPhone must be unlocked, trusted, in Developer Mode and reachable (USB or same Wi-Fi).
# Signing is automatic (team RWNFPY7RQK); Xcode must be signed in to that account.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
die() { echo "error: $*" >&2; exit 1; }

xcodegen generate --quiet
xcodebuild -project GlucoBar.xcodeproj -scheme GlucoBarPhone -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath build/phone -allowProvisioningUpdates build -quiet
APP=build/phone/Build/Products/Debug-iphoneos/GlucoBar.app

DEVICES=$(xcrun devicectl list devices 2>/dev/null | awk 'NR>2 && /iPhone/ && !/unavailable/')
[[ -n ${1:-} ]] && DEVICES=$(grep -F "$1" <<<"$DEVICES" || true)
DEVICE=$(awk '{for (i=1;i<=NF;i++) if ($i ~ /^[0-9A-F-]{36}$/) {print $i; exit}}' <<<"$DEVICES")
[[ -n $DEVICE ]] || die "no available iPhone (xcrun devicectl list devices): unlock it and connect USB or Wi-Fi"
xcrun devicectl device install app --device "$DEVICE" "$APP"
xcrun devicectl device process launch --device "$DEVICE" dev.moti.glucobar || true
