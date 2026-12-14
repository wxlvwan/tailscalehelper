#!/bin/zsh
set -eu
cd "${0:A:h}"
app="Tailscale直连助手.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
module_cache=$(mktemp -d /tmp/tailscale-v15-build.XXXXXX)
trap 'rm -rf "$module_cache"' EXIT
xcrun swiftc -swift-version 5 -O -target arm64-apple-macosx13.0 -module-cache-path "$module_cache" -framework AppKit -framework Network -framework SystemConfiguration -framework CryptoKit Source/Core.swift Source/Policy.swift Source/Session.swift Source/LogStore.swift Source/NetworkMonitor.swift Source/WANMonitor.swift Source/Coordinator.swift Source/main.swift -o "$app/Contents/MacOS/TailscaleDirectHelper"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>TailscaleDirectHelper</string>
<key>CFBundleIdentifier</key><string>local.jonebin.TailscaleDirectHelper</string>
<key>CFBundleName</key><string>Tailscale直连助手</string>
<key>CFBundleDisplayName</key><string>Tailscale直连助手</string>
<key>CFBundleVersion</key><string>6</string>
<key>CFBundleShortVersionString</key><string>1.5</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
echo "已构建：$PWD/$app"
