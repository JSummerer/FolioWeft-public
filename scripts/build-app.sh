#!/bin/zsh
set -euo pipefail

cd -- "$(dirname -- "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
delivery="$PWD/.build"
identifier="local.folioweft.reader"
# Keep a verification build, its SwiftPM products and its preferences independent of the demo.
if [[ -n "${FOLIOWEFT_DELIVERY:-}" ]]; then
    [[ "$FOLIOWEFT_DELIVERY" =~ ^[a-zA-Z0-9-]+$ && ! -L "$delivery" && ! -L "$delivery/$FOLIOWEFT_DELIVERY" ]] ||
        { print -u2 'Invalid local build name or directory.'; exit 2; }
    delivery="$delivery/$FOLIOWEFT_DELIVERY"
    identifier="$identifier.$FOLIOWEFT_DELIVERY"
    set -- --scratch-path "$delivery" "$@"
fi
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$delivery/ModuleCache}"
swift build "$@" --product FolioWeft
bin_path="$(swift build "$@" --show-bin-path)"
bundle="$delivery/FolioWeft.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$bin_path/FolioWeft" "$bundle/Contents/MacOS/FolioWeft"
install -m 644 Resources/FolioWeft.icns "$bundle/Contents/Resources/FolioWeft.icns"
install -m 644 Resources/FolioWeftBook.png "$bundle/Contents/Resources/FolioWeftBook.png"
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>FolioWeft</string>
    <key>CFBundleIdentifier</key>
    <string>$identifier</string>
    <key>CFBundleIconFile</key>
    <string>FolioWeft.icns</string>
    <key>CFBundleName</key>
    <string>FolioWeft</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>3</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$bundle"
# Finder watches the outer bundle when a development build is replaced in place.
touch "$bundle"
printf '%s\n' "$bundle"
