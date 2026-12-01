#!/bin/bash
# Builds RC Sessions and installs it on the iPhone. Signing uses the team's App Store Connect API
# key, so Xcode can manage the push-enabled profile without an
# account signed in. Override with ASC_KEY_PATH / ASC_KEY_ID / ASC_ISSUER_ID / DEVICE_ID.
set -euo pipefail
cd "$(dirname "$0")"
# Settings (team, bundle id, signing key, device) come from local.env; see local.env.example.
[[ -f local.env ]] && { set -a; source local.env; set +a; }
export RCS_VERSION="$(cat ../VERSION)"
: "${RCS_TEAM_ID:?Set RCS_TEAM_ID in ios/local.env}" "${RCS_BUNDLE_ID:?Set RCS_BUNDLE_ID in ios/local.env}"

ASC_KEY_PATH="${ASC_KEY_PATH:-$HOME/AuthKey_${ASC_KEY_ID:-}.p8}"
DEVICE_ID="${DEVICE_ID:?Set DEVICE_ID in ios/local.env}"

AUTH=(-allowProvisioningUpdates)
[[ -n "${ASC_KEY_ID:-}" ]] && AUTH+=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")

xcodegen generate >/dev/null
xcodebuild -project RCSessions.xcodeproj -scheme RCSessions -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_ID" -derivedDataPath build \
  "${AUTH[@]}" \
  build | grep -E 'error:|BUILD'
xcrun devicectl device install app --device "$DEVICE_ID" build/Build/Products/Debug-iphoneos/RCSessions.app | grep -iE 'App installed|error'
