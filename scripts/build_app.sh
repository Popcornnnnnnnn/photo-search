#!/usr/bin/env bash
#
# build_app.sh — assemble a distributable LiquidGlassDemo.app from the SwiftPM
# build. Produces dist/LiquidGlassDemo.app with an Info.plist, an AppIcon.icns,
# the embedded Sparkle framework, and (if a Developer ID is configured in app.yml)
# a hardened-runtime code signature.
#
# Usage:
#   scripts/build_app.sh [--version X.Y.Z] [--build N] [--scratch]
#
# Without a configured Developer ID it emits an UNSIGNED bundle — fine for local
# testing, not for distribution. See RELEASE.md for the full pipeline.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="app.yml"
yaml_get() { sed -n "s/^$1:[[:space:]]*\"\{0,1\}\([^\"#]*[^\"# ]\)\"\{0,1\}.*/\1/p" "$CONFIG" | head -1; }

APP_NAME="$(yaml_get app_name)"
EXECUTABLE="$(yaml_get executable)"
BUNDLE_ID="$(yaml_get bundle_identifier)"
CATEGORY="$(yaml_get category)"
MIN_OS="$(yaml_get minimum_system_version)"
FEED_URL="$(yaml_get feed_url)"
ED_KEY="$(yaml_get sparkle_public_ed_key)"
DEV_ID="${PHOTO_SEARCH_CODESIGN_IDENTITY-$(yaml_get developer_id_application)}"
URL_SCHEME="$(yaml_get url_scheme)"

VERSION="1.0.0"
BUILD="1"
SCRATCH=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --build)   BUILD="$2";   shift 2 ;;
    --scratch) SCRATCH=1; shift ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [[ "$SCRATCH" != 1 && -n "$(git status --porcelain)" ]]; then
  echo "A release build requires a clean committed tree. Use --scratch for a test build." >&2
  exit 1
fi

DIST="${PHOTO_SEARCH_DIST_DIR:-dist}"
APP="$DIST/$APP_NAME.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RES="$CONTENTS/Resources"
FW="$CONTENTS/Frameworks"

echo "==> Building $APP_NAME $VERSION ($BUILD)"
rm -rf "$APP"
mkdir -p "$MACOS" "$RES" "$FW"

# 1. Release binary.
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
# Swift Build can stamp the deployment target as the SDK version. AppKit then
# renders compatibility-era window controls even when compiled with a new SDK.
# Keep minimum OS support separate from the SDK used for native system styling.
swift build -c release --sdk "$SDK_PATH" --product "$EXECUTABLE" \
  -Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_OS" -Xlinker "$SDK_VERSION"
BIN_DIR="$(swift build -c release --sdk "$SDK_PATH" --show-bin-path)"
BUILD_INFO="$(xcrun vtool -show-build "$BIN_DIR/$EXECUTABLE")"
BUILT_SDK="$(awk '$1 == "sdk" {print $2; exit}' <<< "$BUILD_INFO")"
BUILT_MIN_OS="$(awk '$1 == "minos" {print $2; exit}' <<< "$BUILD_INFO")"
version_key() { awk -F. '{printf "%d.%d.%d", $1, $2, $3}' <<< "$1"; }
if [[ -z "$BUILT_SDK" || -z "$BUILT_MIN_OS" \
   || "$(version_key "$BUILT_SDK")" != "$(version_key "$SDK_VERSION")" \
   || "$(version_key "$BUILT_MIN_OS")" != "$(version_key "$MIN_OS")" ]]; then
  echo "Incorrect Mach-O build versions: SDK $BUILT_SDK (expected $SDK_VERSION), minimum OS $BUILT_MIN_OS (expected $MIN_OS)." >&2
  exit 1
fi
echo "==> Verified native build: SDK $BUILT_SDK, minimum macOS $BUILT_MIN_OS"
cp "$BIN_DIR/$EXECUTABLE" "$MACOS/$EXECUTABLE"

# 1b. SwiftPM resource bundle (the compiled string catalog backing L10n).
RSRC_BUNDLE="$BIN_DIR/${EXECUTABLE}_${EXECUTABLE}.bundle"
if [[ -d "$RSRC_BUNDLE" ]]; then
  cp -R "$RSRC_BUNDLE" "$RES/"
fi

# 2. Embed Sparkle and point the executable at Contents/Frameworks.
SPARKLE_FW="$(find .build/artifacts -path '*Sparkle.xcframework*/macos-*/Sparkle.framework' -type d | head -1)"
[[ -n "$SPARKLE_FW" ]] || { echo "Sparkle.framework not found — run 'swift build' first" >&2; exit 1; }
cp -R "$SPARKLE_FW" "$FW/"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$MACOS/$EXECUTABLE" 2>/dev/null || true

# 3. App icon: render the SwiftUI icon to PNG (via the app itself), then icns.
ICON_PNG="$(mktemp -t icon).png"
"$MACOS/$EXECUTABLE" --icon "$ICON_PNG"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z "$s" "$s"           "$ICON_PNG" --out "$ICONSET/icon_${s}x${s}.png"    >/dev/null
  sips -z "$((s*2))" "$((s*2))" "$ICON_PNG" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$RES/AppIcon.icns"

# 4. Info.plist. The Sparkle keys are written only when a real Ed25519 public key
#    is configured — otherwise the app would start Sparkle with an invalid key and
#    show a configuration error at launch. Without them, Updater stays dormant.
SPARKLE_KEYS=""
if [[ -n "$ED_KEY" && "$ED_KEY" != *"TODO"* ]]; then
  SPARKLE_KEYS="    <key>SUFeedURL</key><string>$FEED_URL</string>
    <key>SUPublicEDKey</key><string>$ED_KEY</string>
    <key>SUEnableInstallerLauncherService</key><true/>"
else
  echo "ℹ️  Sparkle keys omitted (sparkle_public_ed_key not set) — auto-update stays off in this build."
fi

# Deep-link URL scheme (CFBundleURLTypes) — only when configured in app.yml.
URL_KEYS=""
if [[ -n "$URL_SCHEME" ]]; then
  URL_KEYS="    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key><string>$BUNDLE_ID</string>
            <key>CFBundleURLSchemes</key>
            <array><string>$URL_SCHEME</string></array>
        </dict>
    </array>"
fi

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleExecutable</key><string>$EXECUTABLE</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSMinimumSystemVersion</key><string>$MIN_OS</string>
    <key>LSApplicationCategoryType</key><string>$CATEGORY</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPhotoLibraryUsageDescription</key><string>Photo Search reads your Photos library locally on your Mac to index photos and videos for search and playback.</string>
    <key>NSAppleEventsUsageDescription</key><string>Photo Search opens the selected item in Photos so you can manage it there.</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
$URL_KEYS
$SPARKLE_KEYS
</dict>
</plist>
PLIST

# 5. PkgInfo.
printf 'APPL????' > "$CONTENTS/PkgInfo"

# 6. Code signing (only when a real Developer ID is configured).
if [[ "$DEV_ID" == *"YOUR NAME"* || -z "$DEV_ID" ]]; then
  echo "⚠️  UNSIGNED build — set developer_id_application in app.yml to sign (see RELEASE.md)."
else
  echo "==> Signing with: $DEV_ID"
  SP_VER="$FW/Sparkle.framework/Versions/B"
  # Sparkle's nested helpers must be signed first, then the framework, then the app.
  for item in \
    "$SP_VER/XPCServices/Installer.xpc" \
    "$SP_VER/XPCServices/Downloader.xpc" \
    "$SP_VER/Autoupdate" \
    "$SP_VER/Updater.app"; do
    [[ -e "$item" ]] && codesign -f -o runtime --timestamp -s "$DEV_ID" "$item"
  done
  codesign -f -o runtime --timestamp -s "$DEV_ID" "$FW/Sparkle.framework"
  codesign -f -o runtime --timestamp --entitlements scripts/PhotoSearch.entitlements -s "$DEV_ID" "$MACOS/$EXECUTABLE"
  codesign -f -o runtime --timestamp --entitlements scripts/PhotoSearch.entitlements -s "$DEV_ID" "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"
fi

echo "==> Built $APP"
