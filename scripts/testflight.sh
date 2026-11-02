#!/bin/zsh
# Archives Dustjacket and uploads it to App Store Connect for TestFlight.
# Works over SSH: the archive is built unsigned and ad-hoc signed with its entitlements (no keychain needed), and
# the export is signed by Xcode's cloud-managed distribution certificate before the upload.
# The build number is the commit count, so every upload from a new commit is unique.
set -euo pipefail
cd "${0:A:h}/.."
XCODEGEN=/opt/homebrew/bin/xcodegen  # by path: Homebrew first on PATH breaks the export (its rsync lacks -E)

BUILD=$(git rev-list --count HEAD)
OUT=build/testflight/$(date +%Y-%m-%d)-$(git rev-parse --short HEAD)
LOG=build/testflight/last.log
mkdir -p "$OUT"

cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>destination</key><string>upload</string>
	<key>method</key><string>app-store-connect</string>
	<key>signingStyle</key><string>automatic</string>
	<key>teamID</key><string>7YRDJ7AV9J</string>
	<key>uploadSymbols</key><true/>
</dict>
</plist>
PLIST

{
  echo "== Dustjacket build $BUILD ($(git rev-parse --short HEAD))"
  "$XCODEGEN" generate --quiet
  xcodebuild -project Dustjacket.xcodeproj -scheme Dustjacket -configuration Release \
    -destination "generic/platform=iOS" -archivePath "$OUT/Dustjacket.xcarchive" \
    DEVELOPMENT_TEAM=7YRDJ7AV9J CURRENT_PROJECT_VERSION=$BUILD CODE_SIGNING_ALLOWED=NO archive \
    2>&1 | grep -E "error:|ARCHIVE (SUCCEEDED|FAILED)"
  APP="$OUT/Dustjacket.xcarchive/Products/Applications/Dustjacket.app"
  sign() { # bundle, bundle id, entitlements file
    local ent="$OUT/$2.entitlements"
    cp "$3" "$ent"
    /usr/libexec/PlistBuddy -c "Add :application-identifier string 7YRDJ7AV9J.$2" \
      -c "Add :com.apple.developer.team-identifier string 7YRDJ7AV9J" -c "Add :get-task-allow bool false" "$ent" >/dev/null
    codesign -f -s - --entitlements "$ent" "$1"
  }
  sign "$APP/PlugIns/DustjacketWidgets.appex" com.campanale.dustjacket.widgets Entitlements/DustjacketWidgets.entitlements
  sign "$APP" com.campanale.dustjacket Entitlements/Dustjacket.entitlements
  xcodebuild -exportArchive -archivePath "$OUT/Dustjacket.xcarchive" \
    -exportOptionsPlist "$OUT/ExportOptions.plist" -exportPath "$OUT/export" -allowProvisioningUpdates \
    2>&1 | grep -E "error|Invalid|Upload (succeeded|failed)|EXPORT (SUCCEEDED|FAILED)"
  echo DONE
} 2>&1 | tee "$LOG"
