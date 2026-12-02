#!/bin/zsh
# Builds Today.app (menu-bar only, no Dock icon) into ./build and optionally installs it to /Applications.
#   ./scripts/build-app.sh            # build ./build/Today.app
#   ./scripts/build-app.sh --install  # also copy to /Applications and launch
set -euo pipefail
cd "${0:A:h}/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Today"

# Assemble and sign outside ~/Documents: iCloud/File Provider can re-add Finder attributes there, which breaks codesign.
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Today.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Today"

swift scripts/make-icon.swift "$STAGE/AppIcon.iconset" >/dev/null
iconutil -c icns "$STAGE/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Today</string>
    <key>CFBundleDisplayName</key><string>Today</string>
    <key>CFBundleIdentifier</key><string>local.prio</string>
    <key>CFBundleExecutable</key><string>Today</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSCalendarsFullAccessUsageDescription</key><string>Today shows your upcoming events in its priority list.</string>
    <key>NSCalendarsUsageDescription</key><string>Today shows your upcoming events in its priority list.</string>
    <key>NSAppleEventsUsageDescription</key><string>Today reads your Mail inbox to rank emails alongside your other work.</string>
</dict>
</plist>
PLIST

xattr -cr "$APP"
codesign --force --sign - "$APP"
mkdir -p build
rm -rf build/Today.app
ditto --norsrc "$APP" build/Today.app
echo "Built build/Today.app"

if [[ "${1:-}" == "--install" ]]; then
    pkill -x Today 2>/dev/null || true
    pkill -x Prio 2>/dev/null || true      # the app's previous name
    for _ in {1..50}; do pgrep -x Today >/dev/null || pgrep -x Prio >/dev/null || break; sleep 0.1; done
    rm -rf /Applications/Prio.app
    rm -rf /Applications/Today.app
    ditto --norsrc "$APP" /Applications/Today.app
    open /Applications/Today.app
    echo "Installed and launched /Applications/Today.app"
fi
