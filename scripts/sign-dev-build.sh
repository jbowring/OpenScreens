#!/bin/sh
# This script signs the local Debug build of OpenScreens with the Apple
# Development certificate in the login keychain. A signed build gets through
# the macOS application firewall, which shuts down the UDP media sockets of an
# unsigned app. The build is signed without entitlements, so the script needs
# no provisioning profile.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/build/DerivedData/Build/Products/Debug/OpenScreens.app}"
IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')"

if [ -z "$IDENTITY" ]; then
    echo "No Apple Development identity was found in the keychain." >&2
    exit 1
fi

codesign --force --deep --timestamp=none --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"
codesign -dv "$APP" 2>&1 | grep -E "^(Identifier|Authority|TeamIdentifier)="
