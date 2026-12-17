#!/bin/bash
# Build and sign ShootCal Backup.app with the pinned rclone engine.
#   SIGN_IDENTITY   codesign identity (default: the first "Developer ID Application", else ad hoc)
#   NOTARY_PROFILE  notarytool keychain profile; when set, the app is notarized and stapled
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(cat VERSION)
build_number=${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}

bash scripts/prepare-engine.sh
# SwiftPM stamps the deployment target as the SDK version, so macOS would draw the window in its
# old pre-Liquid Glass style. Stamp the SDK the app is really built with.
sdk_version=$(xcrun --sdk macosx --show-sdk-version)
swift build -c release --arch arm64 -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$sdk_version"
bin=$(swift build -c release --arch arm64 --show-bin-path)

app="build/ShootCal Backup.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/DriveSync" "$app/Contents/MacOS/ShootCal Backup"
cp Vendor/rclone "$app/Contents/MacOS/rclone"
# Validate both native executables before signing or notarizing the app.
for executable in "$app"/Contents/MacOS/*; do
  if [[ $(lipo -archs "$executable") != arm64 ]]; then
    echo "$executable must contain only Apple silicon code" >&2; exit 1
  fi
  minimum=$(xcrun vtool -show-build "$executable" | awk '$1 == "minos" { print $2 }')
  if [[ "$minimum" != 14.0 ]]; then
    echo "$executable must target the advertised minimum, macOS 14.0" >&2; exit 1
  fi
done
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp LICENSE THIRD-PARTY.txt "$app/Contents/Resources/"
# The page the browser shows when Google sign-in finishes.
cp Resources/sign-in-page.html "$app/Contents/Resources/"
# Quick setup's Google OAuth client (ShootCal's project). Kept out of the public repository.
if [[ -f Resources/quick-setup-client.json ]]; then
  cp Resources/quick-setup-client.json "$app/Contents/Resources/"
  chmod 0644 "$app/Contents/Resources/quick-setup-client.json"
else
  echo "Note: Resources/quick-setup-client.json is missing; Quick setup will be unavailable." >&2
fi
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.shootcal.backup</string>
  <key>CFBundleName</key><string>ShootCal Backup</string>
  <key>CFBundleDisplayName</key><string>ShootCal Backup</string>
  <key>CFBundleExecutable</key><string>ShootCal Backup</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build_number</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSRequiresNativeExecution</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>© 2026 Ryan Smith Photography, LLC, the makers of ShootCal. MIT License. Includes rclone (MIT).</string>
</dict>
</plist>
PLIST

# The background agent for nightly backups, registered by the app through SMAppService.
mkdir -p "$app/Contents/Library/LaunchAgents"
cat > "$app/Contents/Library/LaunchAgents/com.shootcal.backup.agent.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.shootcal.backup.agent</string>
  <key>BundleProgram</key><string>Contents/MacOS/ShootCal Backup</string>
  <key>ProgramArguments</key><array><string>ShootCal Backup</string><string>__agent</string></array>
  <key>StartInterval</key><integer>120</integer>
  <key>RunAtLoad</key><true/>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>AssociatedBundleIdentifiers</key><array><string>com.shootcal.backup</string></array>
</dict>
</plist>
PLIST
plutil -lint "$app/Contents/Library/LaunchAgents/com.shootcal.backup.agent.plist" >/dev/null

# AppleDouble (._) files break signatures and update archives.
find "$app" -name '._*' -delete
xattr -cr "$app"

identity=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)}
identity=${identity:--}
flags=(--force --options runtime)
[[ "$identity" != "-" ]] && flags+=(--timestamp)
codesign "${flags[@]}" --sign "$identity" "$app/Contents/MacOS/rclone"
codesign "${flags[@]}" --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
echo "Signed with: $identity"

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  zip="build/ShootCal-Backup-$version-Apple-Silicon.zip"
  ditto -c -k --norsrc --keepParent "$app" "$zip"
  xcrun notarytool submit "$zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  rm -f "$zip"
  ditto -c -k --norsrc --keepParent "$app" "$zip"
  echo "Notarized: $zip"
fi
echo "Built $app ($version, build $build_number)"
