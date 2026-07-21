#!/usr/bin/env bash
# Builds txoko.app from the SPM package and zips it for release.
#   scripts/package-app.sh [version]        (default: git describe)
# Output: dist/txoko.app + dist/txoko-macos.zip
# Signing: uses a "Developer ID Application" identity when one exists in the
# keychain, otherwise ad-hoc (Gatekeeper then needs right-click → Open once;
# install.sh strips quarantine instead).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/app"
DIST="$ROOT/dist"
VERSION="${1:-$(git -C "$ROOT" describe --tags --always 2>/dev/null | sed 's/^v//')}"
BUNDLE="$DIST/txoko.app"

echo "==> building release binary (v$VERSION)"
# The combined `--arch a --arch b` invocation fails under CommandLineTools-only
# setups; per-arch builds + lipo work everywhere.
BIN="$DIST/txoko-universal"
mkdir -p "$DIST"
if swift build -c release --package-path "$APP_DIR" --arch arm64 &&
   swift build -c release --package-path "$APP_DIR" --arch x86_64; then
  A="$(swift build -c release --package-path "$APP_DIR" --arch arm64 --show-bin-path)/txoko"
  X="$(swift build -c release --package-path "$APP_DIR" --arch x86_64 --show-bin-path)/txoko"
  lipo -create "$A" "$X" -output "$BIN"
  echo "    universal: $(lipo -archs "$BIN")"
else
  echo "    per-arch build failed, falling back to host arch"
  swift build -c release --package-path "$APP_DIR"
  BIN="$(swift build -c release --package-path "$APP_DIR" --show-bin-path)/txoko"
fi

echo "==> rendering icon"
mkdir -p "$DIST"
ICONSET="$DIST/txoko.iconset"
rm -rf "$ICONSET" "$BUNDLE"
mkdir -p "$ICONSET"
for px in 16 32 64 128 256 512 1024; do
  swift "$ROOT/scripts/make-icon.swift" "$ICONSET/icon_${px}x${px}.png" "$px" >/dev/null
done
for px in 16 32 128 256 512; do
  cp "$ICONSET/icon_$((px * 2))x$((px * 2)).png" "$ICONSET/icon_${px}x${px}@2x.png"
done
iconutil -c icns "$ICONSET" -o "$DIST/txoko.icns"

echo "==> assembling bundle"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"
cp "$BIN" "$BUNDLE/Contents/MacOS/txoko"
cp "$DIST/txoko.icns" "$BUNDLE/Contents/Resources/txoko.icns"
cat > "$BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>txoko</string>
    <key>CFBundleIdentifier</key><string>eus.eneko.txoko</string>
    <key>CFBundleName</key><string>txoko</string>
    <key>CFBundleDisplayName</key><string>txoko</string>
    <key>CFBundleIconFile</key><string>txoko</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>MIT</string>
</dict>
</plist>
PLIST

echo "==> signing"
IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
  | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"')" || true
if [ -n "${IDENTITY:-}" ]; then
  echo "    using $IDENTITY"
  codesign --force --options runtime --sign "$IDENTITY" "$BUNDLE"
else
  echo "    no Developer ID in keychain — ad-hoc signing"
  codesign --force --sign - "$BUNDLE"
fi
codesign --verify "$BUNDLE"

echo "==> zipping"
rm -f "$DIST/txoko-macos.zip"
ditto -c -k --keepParent "$BUNDLE" "$DIST/txoko-macos.zip"
rm -rf "$ICONSET"
echo "==> done: $DIST/txoko-macos.zip"
