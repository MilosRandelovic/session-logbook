#!/usr/bin/env bash

# The executable inside the bundle and the release archive use this name, which the cask URL
# and the build products depend on. The bundle itself is named after DISPLAY_NAME.
APP_NAME="Logbook"
DISPLAY_NAME="Logbook"
MCP_NAME="logbook-mcp"
BUNDLE_ID="com.milosrandelovic.logbook"
SHORT_VERSION="2.0.0"
BUILD_VERSION="1"
MIN_MACOS="14.0"
COPYRIGHT="Copyright © 2026 Miloš Ranđelović"

assemble_bundle() {
  local root
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  cd "$root"

  echo "==> Building release binaries"
  # SwiftPM passes the deployment target to the linker but not the SDK version, so ld otherwise
  # stamps the binary as SDK 14. AppKit uses this stamp when choosing system-control styling;
  # record the SDK actually used so local and release builds get the current native appearance.
  local sdk_version
  sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
  swift build -c release -Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_MACOS" -Xlinker "$sdk_version"
  local bin_dir
  bin_dir="$(swift build -c release --show-bin-path)"

  APP="$root/$DISPLAY_NAME.app"
  local contents="$APP/Contents"
  rm -rf "$APP"
  mkdir -p "$contents/MacOS" "$contents/Resources"
  cp "$bin_dir/$APP_NAME" "$contents/MacOS/$APP_NAME"
  cp "$bin_dir/$MCP_NAME" "$contents/MacOS/$MCP_NAME"
  # Beside the binaries its name would be that of the app's executable, as most Macs don't tell case apart.
  mkdir -p "$contents/Resources/bin"
  cp "$root/CommandLine/logbook" "$contents/Resources/bin/logbook"
  cp -R "$root/Integrations" "$contents/Resources/Integrations"
  plutil -replace version -string "$SHORT_VERSION" \
    "$contents/Resources/Integrations/Codex/plugins/logbook/.codex-plugin/plugin.json"
  plutil -replace version -string "$SHORT_VERSION" \
    "$contents/Resources/Integrations/ClaudeCode/plugins/logbook/.claude-plugin/plugin.json"
  plutil -replace version -string "$SHORT_VERSION" \
    "$contents/Resources/Integrations/Grok/plugins/logbook/.claude-plugin/plugin.json"
  plutil -replace plugins.0.version -string "$SHORT_VERSION" \
    "$contents/Resources/Integrations/ClaudeCode/.claude-plugin/marketplace.json"

  assemble_icon "$root" "$contents"

  cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key><string>$DISPLAY_NAME</string>
	<key>CFBundleDisplayName</key><string>$DISPLAY_NAME</string>
	<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
	<key>CFBundleExecutable</key><string>$APP_NAME</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>CFBundleIconName</key><string>AppIcon</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$SHORT_VERSION</string>
	<key>CFBundleVersion</key><string>$BUILD_VERSION</string>
	<key>NSHumanReadableCopyright</key><string>$COPYRIGHT</string>
	<key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>CFBundleDocumentTypes</key>
	<array>
		<dict>
			<key>CFBundleTypeName</key><string>Folder</string>
			<key>CFBundleTypeRole</key><string>Viewer</string>
			<key>LSHandlerRank</key><string>Alternate</string>
			<key>LSItemContentTypes</key><array><string>public.folder</string></array>
		</dict>
	</array>
</dict>
</plist>
PLIST
}

assemble_icon() {
  local root="$1"
  local contents="$2"
  local compiled_assets="$root/.build/$APP_NAME-icon-assets"
  rm -rf "$compiled_assets"
  mkdir -p "$compiled_assets"
  if xcrun actool "$root/Assets/AppIcon.icon" \
    --compile "$compiled_assets" \
    --platform macosx \
    --minimum-deployment-target "$MIN_MACOS" \
    --app-icon AppIcon \
    --output-partial-info-plist "$compiled_assets/partial.plist" \
    --standalone-icon-behavior all >/dev/null; then
    cp "$compiled_assets/AppIcon.icns" "$contents/Resources/AppIcon.icns"
    cp "$compiled_assets/Assets.car" "$contents/Resources/Assets.car"
  else
    echo "==> Icon Composer unavailable; building the rendered fallback icon"
    local iconset="$root/.build/$APP_NAME.iconset"
    rm -rf "$iconset"
    mkdir -p "$iconset"
    sips -z 16 16 "$root/Assets/AppIcon.png" --out "$iconset/icon_16x16.png" >/dev/null
    sips -z 32 32 "$root/Assets/AppIcon.png" --out "$iconset/icon_16x16@2x.png" >/dev/null
    sips -z 32 32 "$root/Assets/AppIcon.png" --out "$iconset/icon_32x32.png" >/dev/null
    sips -z 64 64 "$root/Assets/AppIcon.png" --out "$iconset/icon_32x32@2x.png" >/dev/null
    sips -z 128 128 "$root/Assets/AppIcon.png" --out "$iconset/icon_128x128.png" >/dev/null
    sips -z 256 256 "$root/Assets/AppIcon.png" --out "$iconset/icon_128x128@2x.png" >/dev/null
    sips -z 256 256 "$root/Assets/AppIcon.png" --out "$iconset/icon_256x256.png" >/dev/null
    sips -z 512 512 "$root/Assets/AppIcon.png" --out "$iconset/icon_256x256@2x.png" >/dev/null
    sips -z 512 512 "$root/Assets/AppIcon.png" --out "$iconset/icon_512x512.png" >/dev/null
    sips -z 1024 1024 "$root/Assets/AppIcon.png" --out "$iconset/icon_512x512@2x.png" >/dev/null
    iconutil -c icns "$iconset" -o "$contents/Resources/AppIcon.icns"
  fi
}
