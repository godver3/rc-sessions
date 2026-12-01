#!/bin/bash
# Builds a development-signed RC Sessions and publishes an over-the-air install page that the
# helper serves at /ota/, reachable from the phone over Tailscale HTTPS:
#   https://<your-mac>.<tailnet>.ts.net:8448/ota/   (open in Safari on the phone, tap Install)
# One-time: tailscale serve --bg --https=8448 http://127.0.0.1:4748
# The phone must be in the team's registered devices. Signs with the App Store Connect key.
set -euo pipefail
cd "$(dirname "$0")"
# Settings (team, bundle id, signing key, device) come from local.env; see local.env.example.
[[ -f local.env ]] && { set -a; source local.env; set +a; }
export RCS_VERSION="$(cat ../VERSION)"
: "${RCS_TEAM_ID:?Set RCS_TEAM_ID in ios/local.env}" "${RCS_BUNDLE_ID:?Set RCS_BUNDLE_ID in ios/local.env}"

BASE="${OTA_BASE:?Set OTA_BASE in ios/local.env}"
ASC_KEY_PATH="${ASC_KEY_PATH:-$HOME/AuthKey_${ASC_KEY_ID:-}.p8}"
AUTH=(-allowProvisioningUpdates)
[[ -n "${ASC_KEY_ID:-}" ]] && AUTH+=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")

OUT=build/ota
rm -rf "$OUT/RCSessions.xcarchive" "$OUT/export"
mkdir -p "$OUT"
xcodegen generate >/dev/null
xcodebuild -project RCSessions.xcodeproj -scheme RCSessions -configuration Debug -destination 'generic/platform=iOS' \
  -archivePath "$OUT/RCSessions.xcarchive" "${AUTH[@]}" archive | grep -E 'error:|ARCHIVE'

cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>debugging</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$RCS_TEAM_ID</string>
  <key>thinning</key><string>&lt;none&gt;</string>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$OUT/RCSessions.xcarchive" -exportPath "$OUT/export" \
  -exportOptionsPlist "$OUT/ExportOptions.plist" "${AUTH[@]}" | grep -E 'error:|EXPORT'

SITE="$OUT/site"
rm -rf "$SITE" && mkdir -p "$SITE"
cp "$OUT/export/RCSessions.ipa" "$SITE/"
cp RCSessions/Assets.xcassets/AppIcon.appiconset/AppIcon.png "$SITE/icon.png"
sips -Z 57 "$SITE/icon.png" --out "$SITE/icon57.png" >/dev/null
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleShortVersionString' "$OUT/RCSessions.xcarchive/Info.plist")
BUILT=$(date '+%-d %b %Y, %H:%M')

cat > "$SITE/manifest.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>items</key><array><dict>
  <key>assets</key><array>
    <dict><key>kind</key><string>software-package</string><key>url</key><string>$BASE/RCSessions.ipa</string></dict>
    <dict><key>kind</key><string>display-image</string><key>url</key><string>$BASE/icon57.png</string></dict>
    <dict><key>kind</key><string>full-size-image</string><key>url</key><string>$BASE/icon.png</string></dict>
  </array>
  <key>metadata</key><dict>
    <key>bundle-identifier</key><string>$RCS_BUNDLE_ID</string>
    <key>bundle-version</key><string>$VERSION</string>
    <key>kind</key><string>software</string>
    <key>title</key><string>RC Sessions</string>
  </dict>
</dict></array></dict></plist>
PLIST

cat > "$SITE/index.html" <<HTML
<!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Install RC Sessions</title>
<body style="font-family:-apple-system;background:#16120f;color:#f4ede4;text-align:center;padding:48px 24px">
<img src="icon.png" width="120" style="border-radius:27px"><h1>RC Sessions</h1>
<p>Built $BUILT</p>
<p><a style="display:inline-block;padding:14px 28px;border-radius:14px;background:#d97757;color:#fff;text-decoration:none;font-weight:600"
 href="itms-services://?action=download-manifest&amp;url=$BASE/manifest.plist">Install</a></p>
</body>
HTML
echo "Install page: $BASE/"
