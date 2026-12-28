
cat > "$NEW/Contents/Info.plist" <<'SIMPLECUT_END'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>app.simplecut.SimpleCut</string>
  <key>CFBundleName</key><string>SimpleCut</string>
  <key>CFBundleExecutable</key><string>SimpleCut</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.1</string>
  <key>CFBundleVersion</key><string>16</string>
  <key>CFBundleDevelopmentRegion</key><string>en-GB</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>SimpleCut uses the microphone to record your voice-over.</string>
  <key>NSDesktopFolderUsageDescription</key><string>SimpleCut opens the videos, music and pictures you add from your Desktop.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>SimpleCut opens the videos, music and pictures you add from your Documents folder.</string>
  <key>NSDownloadsFolderUsageDescription</key><string>SimpleCut opens the videos, music and pictures you add from your Downloads folder.</string>
  <key>NSRemovableVolumesUsageDescription</key><string>SimpleCut opens the videos, music and pictures you add from external drives.</string>
  <key>UTExportedTypeDeclarations</key><array><dict>
    <key>UTTypeIdentifier</key><string>app.simplecut.project</string>
    <key>UTTypeDescription</key><string>SimpleCut Project</string>
    <key>UTTypeConformsTo</key><array><string>public.json</string></array>
    <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>simplecut</string></array></dict>
  </dict></array>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>SimpleCut Project</string>
    <key>CFBundleTypeRole</key><string>Editor</string>
    <key>LSHandlerRank</key><string>Owner</string>
    <key>LSItemContentTypes</key><array><string>app.simplecut.project</string></array>
  </dict></array>
</dict></plist>
SIMPLECUT_END

print "Compiling with ${SDK:t} (this can take a few minutes on an older Mac)…"
if ! "$TOOLS/usr/bin/swiftc" -sdk "$SDK" -target x86_64-apple-macos13.0 -swift-version 5 -parse-as-library \
    -O -whole-module-optimization -num-threads "$(sysctl -n hw.physicalcpu)" -module-name SimpleCut \
    "$WORK"/src/*.swift -o "$NEW/Contents/MacOS/SimpleCut" > "$WORK/log" 2>&1; then
  grep -A3 "error:" "$WORK/log" || cat "$WORK/log"
  fail "The app did not compile. Please send the lines above."
fi

print "Making the icon…"
for size in 16 32 128 256 512; do
  sips -z $size $size "$WORK/icon.png" --out "$WORK/icon.iconset/icon_${size}x${size}.png" > /dev/null
  sips -z $((size * 2)) $((size * 2)) "$WORK/icon.png" --out "$WORK/icon.iconset/icon_${size}x${size}@2x.png" > /dev/null
done
iconutil -c icns "$WORK/icon.iconset" -o "$NEW/Contents/Resources/AppIcon.icns"

print "Signing…"
xattr -cr "$NEW"
codesign --force --sign - "$NEW" 2> /dev/null
codesign --verify --strict "$NEW" || fail "The app could not be signed."

print "Making the disk image…"
ln -s /Applications "$WORK/disk/Applications"
hdiutil create -quiet -volname SimpleCut -srcfolder "$WORK/disk" -format UDZO "$WORK/SimpleCut.dmg"

# Everything worked, so the previous version can now be replaced.
rm -rf "$APP"
ditto "$NEW" "$APP"
mv -f "$WORK/SimpleCut.dmg" "$DMG"
print "\nDone:\n  $APP\n  $DMG"

if [[ ${1:-} != --no-test ]]; then
  print "\nTesting on this Mac (macOS $(sw_vers -productVersion), $(sysctl -n hw.model))…"
  "$APP/Contents/MacOS/SimpleCut" --self-test 2> /dev/null || print "\nSome checks failed. Please send the lines above."
fi
