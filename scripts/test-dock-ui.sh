#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
folder="$PWD/.build/tests/WMacDockUITests.app"
mkdir -p "$folder/Contents/MacOS"
cat > "$folder/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>app.wmac.dock-ui-tests</string>
<key>CFBundleName</key><string>WMac Dock UI Tests</string>
<key>CFBundleExecutable</key><string>WMacDockUITests</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
sources=()
for source in Sources/WMac/*.swift; do
  [[ "$source" == Sources/WMac/main.swift ]] || sources+=("$source")
done
xcrun swiftc -swift-version 6 -o "$folder/Contents/MacOS/WMacDockUITests" Sources/Core/*.swift "${sources[@]}" Tests/DockUI/main.swift
"$folder/Contents/MacOS/WMacDockUITests" "$@"
