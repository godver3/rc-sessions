#!/usr/bin/env bash
# Builds the prebuilt apps and publishes them as a GitHub release.
#
#   ./build.sh ipa        unsigned iOS app  -> dist/RCSessions-<version>-unsigned.ipa
#   ./build.sh apk        Android app       -> dist/RCSessions-<version>.apk
#   ./build.sh release    both, then a GitHub release v<version> with them attached
#
# The version comes from VERSION. `release` needs a clean tree with VERSION's tag not yet released,
# the gh CLI signed in, and RELEASE_REPO (owner/name; default: the origin remote).
# Prebuilt apps use the public ids (dev.rcsessions.app) and have no push notifications: APNs needs your
# own team's key and FCM your own Firebase project. Build them yourself for push (see README.md).
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="$(cat "$ROOT/VERSION")"
DIST="$ROOT/dist"
mkdir -p "$DIST"

build_ipa() {
  echo "==> iOS $VERSION (unsigned)"
  cd "$ROOT/ios"
  # Public ids and no team, whatever local.env says; a sideloading tool re-signs it.
  RCS_VERSION="$VERSION" RCS_BUNDLE_ID=dev.rcsessions.app RCS_TEAM_ID="" xcodegen generate >/dev/null
  rm -rf build/unsigned
  xcodebuild -project RCSessions.xcodeproj -scheme RCSessions -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath build/unsigned \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" CODE_SIGN_ENTITLEMENTS="" \
    build | grep -E 'error:|BUILD' || true
  local app=build/unsigned/Build/Products/Release-iphoneos/RCSessions.app
  [[ -d "$app" ]] || { echo "iOS build failed" >&2; exit 1; }
  local tmp; tmp="$(mktemp -d)"
  mkdir "$tmp/Payload" && cp -R "$app" "$tmp/Payload/"
  (cd "$tmp" && zip -qry "$DIST/RCSessions-$VERSION-unsigned.ipa" Payload)
  rm -rf "$tmp"
  # Put the developer's own project back.
  if [[ -f local.env ]]; then (set -a; . ./local.env; set +a; RCS_VERSION="$VERSION" xcodegen generate >/dev/null); fi
  echo "    $DIST/RCSessions-$VERSION-unsigned.ipa"
}

build_apk() {
  echo "==> Android $VERSION"
  cd "$ROOT/android"
  [[ -f keystore.properties ]] || echo "    (no android/keystore.properties: signing with the debug key)"
  # Prebuilt APKs never carry a Firebase config.
  local gs=app/google-services.json moved=""
  if [[ -f $gs ]]; then mv $gs $gs.hold; moved=1; fi
  trap '[[ -n "$moved" ]] && mv "'"$ROOT"'/android/app/google-services.json.hold" "'"$ROOT"'/android/app/google-services.json"' RETURN
  ./gradlew -q clean assembleRelease
  cp app/build/outputs/apk/release/app-release.apk "$DIST/RCSessions-$VERSION.apk"
  echo "    $DIST/RCSessions-$VERSION.apk"
}

release() {
  cd "$ROOT"
  [[ -z "$(git status --porcelain)" ]] || { echo "Commit or stash your changes first." >&2; exit 1; }
  local repo="${RELEASE_REPO:-$(gh repo view --json nameWithOwner -q .nameWithOwner)}"
  if gh release view "v$VERSION" -R "$repo" >/dev/null 2>&1; then
    echo "v$VERSION is already released on $repo; raise VERSION first." >&2; exit 1
  fi
  build_ipa; build_apk
  cd "$ROOT"
  gh release create "v$VERSION" -R "$repo" --title "RC Sessions $VERSION" \
    --notes "Prebuilt apps. Install the helper on your Mac first (see README). The iOS app is unsigned: sideload it with AltStore or Sideloadly. Prebuilt apps have no push notifications; build from source for those." \
    "$DIST/RCSessions-$VERSION-unsigned.ipa" "$DIST/RCSessions-$VERSION.apk"
}

case "${1:-}" in
  ipa) build_ipa ;;
  apk) build_apk ;;
  release) release ;;
  *) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
