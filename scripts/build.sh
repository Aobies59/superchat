#!/bin/bash
# Builds build/Superchat.app: the SwiftUI app plus the superchat-core helper, signed with a stable identity.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Superchat.app"
BUNDLE_ID="local.superchat.Superchat"
VERSION="0.1.0"
# A new build number for every build: macOS caches an app's icon (e.g. for notifications) per
# version, so an unchanging number keeps whatever icon it cached first.
BUILD_NUMBER="$(date +%Y%m%d%H%M%S)"

# 1. Signal's crypto library (cached after the first build).
"$ROOT/scripts/build-libsignal.sh"

# 1b. whisper.cpp for transcribing audio messages (cached after the first build).
"$ROOT/scripts/build-whisper.sh"

# 2. Go core with all six bridge connectors.
echo "Building superchat-core"
mkdir -p "$ROOT/build"
(cd "$ROOT/core" && CGO_ENABLED=1 CGO_LDFLAGS="-L$ROOT/vendor/lib" MACOSX_DEPLOYMENT_TARGET=15.0 \
  go build -trimpath -ldflags "-s -w" -o "$ROOT/build/superchat-core" ./cmd/superchat-core)
(cd "$ROOT/core" && go build -o "$ROOT/build/scctl" ./cmd/scctl)

# 3. SwiftUI app.
echo "Building Superchat"
(cd "$ROOT/app" && swift build -c release)
SWIFT_BIN="$(cd "$ROOT/app" && swift build -c release --show-bin-path)/Superchat"

# 4. Assemble the bundle.
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$SWIFT_BIN" "$APP/Contents/MacOS/Superchat"
cp "$ROOT/build/superchat-core" "$APP/Contents/MacOS/superchat-core"

# App icon. Superchat's own icon goes in app/Icon/AppIcon.icns. Until there is one, the build
# borrows the Messages icon from this Mac's own copy of Messages: Apple's artwork is never stored
# in the repository. Only the classic .icns is used, not the asset catalog (Assets.car) with the
# layered icon: that is the setup that shows the icon in notifications, not just in the Dock.
ICON="$ROOT/app/Icon/AppIcon.icns"
if [ ! -f "$ICON" ]; then
  ICON="/System/Applications/Messages.app/Contents/Resources/AppIcon.icns"
fi
if [ -f "$ICON" ]; then cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"; fi
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>Superchat</string>
  <key>CFBundleDisplayName</key><string>Superchat</string>
  <key>CFBundleExecutable</key><string>Superchat</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
EOF

# 5. Sign with the Apple Development certificate so keychain and notification grants survive rebuilds.
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')}"
if [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" --identifier "$BUNDLE_ID.core" "$APP/Contents/MacOS/superchat-core"
  codesign --force --options runtime --sign "$IDENTITY" "$APP"
else
  echo "warning: no signing certificate found, signing ad-hoc (permissions must be re-granted after each rebuild)" >&2
  codesign --force --sign - --identifier "$BUNDLE_ID.core" "$APP/Contents/MacOS/superchat-core"
  codesign --force --sign - "$APP"
fi

# 6. Tell macOS the bundle changed, so the Dock and Notification Center pick up the current icon.
# Notification Center keeps the icon it first saw for an app: if that was a blank one, only
# making macOS forget the app (unregister it, restart Notification Center, check it's gone from
# System Settings > Notifications) clears it.
touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" || true

echo "Built $APP"
