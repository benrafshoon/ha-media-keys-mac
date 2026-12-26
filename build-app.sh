#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="HA Media Keys"
HELPER_NAME="HA Media Keys Helper"
MAIN_BUNDLE_ID="io.github.benrafshoon.ha-media-keys"
HELPER_BUNDLE_ID="io.github.benrafshoon.ha-media-keys.helper"
AGENT_PLIST_NAME="${HELPER_BUNDLE_ID}.plist"
VERSION="1.1.0"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
HELPER_BUNDLE="$APP_BUNDLE/Contents/Helpers/$HELPER_NAME.app"
AGENTS_DIR="$APP_BUNDLE/Contents/Library/LaunchAgents"
INSTALL=false

for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=true ;;
    *)
      echo "Usage: $0 [--install]" >&2
      exit 1
      ;;
  esac
done

echo "Building release binaries..."
cd "$ROOT_DIR"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
MAIN_BIN="$BIN_DIR/HAMediaKeysApp"
HELPER_BIN="$BIN_DIR/HAMediaKeysHelper"

if [[ ! -x "$MAIN_BIN" || ! -x "$HELPER_BIN" ]]; then
  echo "Expected binaries not found in $BIN_DIR" >&2
  exit 1
fi

rm -rf "$APP_BUNDLE"
mkdir -p \
  "$APP_BUNDLE/Contents/MacOS" \
  "$APP_BUNDLE/Contents/Resources" \
  "$AGENTS_DIR" \
  "$HELPER_BUNDLE/Contents/MacOS" \
  "$HELPER_BUNDLE/Contents/Resources"

cp "$MAIN_BIN" "$APP_BUNDLE/Contents/MacOS/HAMediaKeysApp"
cp "$HELPER_BIN" "$HELPER_BUNDLE/Contents/MacOS/HAMediaKeysHelper"

SETTINGS_ICON_SRC="$ROOT_DIR/Resources/SettingsAppIcon.icns"
if [[ -f "$SETTINGS_ICON_SRC" ]]; then
  cp "$SETTINGS_ICON_SRC" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

HELPER_ICON_SRC="$ROOT_DIR/Resources/HelperAppIcon.icns"
if [[ -f "$HELPER_ICON_SRC" ]]; then
  cp "$HELPER_ICON_SRC" "$HELPER_BUNDLE/Contents/Resources/AppIcon.icns"
fi

write_plist() {
  local dest="$1"
  local executable="$2"
  local bundle_id="$3"
  cat > "$dest" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>${executable}</string>
  <key>CFBundleIdentifier</key>
  <string>${bundle_id}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>3</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>HA Media Keys connects to your local Home Assistant server to sync media playback controls.</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
  </dict>
</dict>
</plist>
EOF
}

write_plist "$APP_BUNDLE/Contents/Info.plist" "HAMediaKeysApp" "$MAIN_BUNDLE_ID"
write_plist "$HELPER_BUNDLE/Contents/Info.plist" "HAMediaKeysHelper" "$HELPER_BUNDLE_ID"

cat > "$AGENTS_DIR/$AGENT_PLIST_NAME" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${HELPER_BUNDLE_ID}</string>
  <key>BundleProgram</key>
  <string>Contents/Helpers/${HELPER_NAME}.app/Contents/MacOS/HAMediaKeysHelper</string>
  <key>MachServices</key>
  <dict>
    <key>${HELPER_BUNDLE_ID}</key>
    <true/>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>AssociatedBundleIdentifiers</key>
  <array>
    <string>${MAIN_BUNDLE_ID}</string>
    <string>${HELPER_BUNDLE_ID}</string>
  </array>
</dict>
</plist>
EOF

SIGN_IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(.*\)".*/\1/p' || true)"
  if echo "$IDENTITIES" | grep -qx "HA Media Keys Local"; then
    SIGN_IDENTITY="HA Media Keys Local"
  elif [[ -n "$IDENTITIES" ]] && [[ "$(echo "$IDENTITIES" | wc -l | tr -d ' ')" == "1" ]]; then
    SIGN_IDENTITY="$IDENTITIES"
  else
    SIGN_IDENTITY="-"
  fi
fi

if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "Signing with ad-hoc identity (-). Create a self-signed Code Signing certificate"
  echo "named 'HA Media Keys Local' in Keychain Access and re-run to avoid Keychain"
  echo "re-prompts across rebuilds."
else
  echo "Signing with identity: $SIGN_IDENTITY"
fi

# Sign nested helper bundle first, then enclosing main app bundle.
codesign --force --sign "$SIGN_IDENTITY" "$HELPER_BUNDLE"
codesign --force --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "Built: $APP_BUNDLE"

if [[ "$INSTALL" == "true" ]]; then
  DEST="/Applications/$APP_NAME.app"
  LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  LAUNCHD_TARGET="gui/$(id -u)/$HELPER_BUNDLE_ID"
  echo "Installing to $DEST..."
  pkill -x HAMediaKeysHelper 2>/dev/null || true
  pkill -x HAMediaKeysApp 2>/dev/null || true
  sleep 0.3
  rm -rf "$DEST"
  cp -R "$APP_BUNDLE" "$DEST"
  "$LSREG" -f "$DEST" "$DEST/Contents/Helpers/$HELPER_NAME.app" 2>/dev/null || true
  "$DEST/Contents/MacOS/HAMediaKeysApp" --refresh-agent
  sleep 0.5
  if launchctl print "$LAUNCHD_TARGET" 2>&1 | grep -q "needs LWCR update"; then
    # Trigger launchd's repair LWCR update (runs=2) so BTM refreshes the self-signed cdhash.
    launchctl kickstart "$LAUNCHD_TARGET" 2>/dev/null || true
    sleep 0.5
    "$DEST/Contents/MacOS/HAMediaKeysApp" --refresh-agent
  fi
  echo "Installed: $DEST"
fi
