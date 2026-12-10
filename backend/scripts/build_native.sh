#!/bin/zsh
set -euo pipefail

project_dir=${0:A:h:h}
build_dir="$project_dir/.build"
app_dir="$build_dir/PhotoSearchExporter.app"
mkdir -p "$build_dir"
mkdir -p "$app_dir/Contents/MacOS"
cp "$project_dir/native/Info.plist" "$app_dir/Contents/Info.plist"

xcrun swiftc \
  -parse-as-library \
  "$project_dir/native/photo_export.swift" \
  -o "$app_dir/Contents/MacOS/photo-export" \
  -framework AVFoundation \
  -framework AppKit \
  -framework CoreLocation \
  -framework Photos

xcrun swiftc \
  "$project_dir/native/vision_ocr.swift" \
  -o "$build_dir/vision-ocr" \
  -framework Vision \
  -framework ImageIO

resolve_signing_identity() {
  if [[ -n "${PHOTO_SEARCH_CODESIGN_IDENTITY:-}" ]]; then
    print -r -- "$PHOTO_SEARCH_CODESIGN_IDENTITY"
    return 0
  fi

  local identities sha
  identities=$(security find-identity -v -p codesigning 2>/dev/null || true)

  sha=$(printf '%s\n' "$identities" | sed -n 's/^[[:space:]]*[0-9]*)[[:space:]]*\([0-9A-F]\{40\}\)[[:space:]]*"Developer ID Application:.*$/\1/p' | head -n 1)
  if [[ -n "$sha" ]]; then
    print -r -- "$sha"
    return 0
  fi

  sha=$(printf '%s\n' "$identities" | sed -n 's/^[[:space:]]*[0-9]*)[[:space:]]*\([0-9A-F]\{40\}\)[[:space:]]*"Apple Development:.*$/\1/p' | head -n 1)
  if [[ -n "$sha" ]]; then
    print -r -- "$sha"
    return 0
  fi

  print -r -- "-"
}

sign_id=$(resolve_signing_identity)
codesign --force --deep --sign "$sign_id" "$app_dir"
codesign --force --sign "$sign_id" "$build_dir/vision-ocr"

echo "Built native helpers in $build_dir (sign: $sign_id)"
