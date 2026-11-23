#!/bin/sh
# Build a release WorkTracker.app from WorkTracker.xcodeproj.
#
#   scripts/build-app.sh [output-folder]          # default: .build/app
#   BUNDLE_ID=com.example.test scripts/build-app.sh /tmp/test   # separate settings domain
#
# Xcode compiles the String Catalogs (UI, Info.plist privacy strings, Siri phrases), the
# Liquid Glass icon (Resources/AppIcon.icon → Assets.car + AppIcon.icns), extracts the
# App Intents metadata Siri and Shortcuts read, and signs the app (ad hoc, hardened
# runtime, microphone entitlement).
set -eu
cd "$(dirname "$0")/.."

OUT="${1:-.build/app}"
BUNDLE_ID="${BUNDLE_ID:-com.worktracker.app}"
VERSION="${VERSION:-1.7}"
BUILD="${BUILD:-11}"
# Each bundle ID builds in its own folder, so a test or demo build never shares a product
# folder with the installed app's (or another build's) and a failed build can't leave an
# older bundle of another ID behind to be copied.
DERIVED=".build/xcode/$BUNDLE_ID"

xcodebuild -project WorkTracker.xcodeproj -scheme WorkTracker -configuration Release \
    -destination "generic/platform=macOS" -derivedDataPath "$DERIVED" -quiet \
    PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" \
    build

APP="$OUT/WorkTracker.app"
mkdir -p "$OUT"
rm -rf "$APP"
ditto "$DERIVED/Build/Products/Release/WorkTracker.app" "$APP"
built_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
if [ "$built_id" != "$BUNDLE_ID" ]; then
    echo "build-app: built $built_id, expected $BUNDLE_ID" >&2
    exit 1
fi
echo "Built $APP ($BUNDLE_ID $VERSION/$BUILD)"
