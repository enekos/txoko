#!/bin/sh
# txoko installer — grabs the latest GitHub release and drops txoko.app into
# /Applications (or $TXOKO_INSTALL_DIR).
#   curl -fsSL https://raw.githubusercontent.com/enekos/txoko/master/install.sh | sh
set -eu

REPO="enekos/txoko"
DIR="${TXOKO_INSTALL_DIR:-/Applications}"

case "$(uname -s)" in
  Darwin) ;;
  *) echo "txoko's client is macOS-only (the backend runs anywhere Cloudflare does)"; exit 1 ;;
esac

echo "==> finding latest release"
URL=$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" \
  | grep -o '"browser_download_url": *"[^"]*txoko-macos.zip"' \
  | head -1 | sed 's/.*"\(https[^"]*\)"/\1/')
[ -n "$URL" ] || { echo "no txoko-macos.zip asset found on the latest release"; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
echo "==> downloading $URL"
curl -fsSL -o "$TMP/txoko.zip" "$URL"

echo "==> installing to $DIR"
ditto -x -k "$TMP/txoko.zip" "$TMP/unpacked"
rm -rf "$DIR/txoko.app"
mv "$TMP/unpacked/txoko.app" "$DIR/txoko.app"
# Release builds are ad-hoc signed (no Apple Developer ID yet): clear the
# quarantine bit so Gatekeeper doesn't refuse the first launch.
xattr -dr com.apple.quarantine "$DIR/txoko.app" 2>/dev/null || true

echo "==> installed: $DIR/txoko.app"
echo "    open it, point it at your server (or self-host one: see server/README.md),"
echo "    pick a handle, and say kaixo."
