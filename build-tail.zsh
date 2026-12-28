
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
  <key>CFBundleVersion</key><string>17</string>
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

# One program for each kind of Mac, compiled side by side and then joined.
compile() {
  "$TOOLS/usr/bin/swiftc" -sdk "$SDK" -target $1-apple-macos13.0 -swift-version 5 -parse-as-library \
    -O -whole-module-optimization -num-threads "$(sysctl -n hw.physicalcpu)" -module-name SimpleCut \
    "$WORK"/src/*.swift -o "$WORK/SimpleCut-$1" > "$WORK/log-$1" 2>&1
}
print "Compiling for Intel and Apple silicon with ${SDK:t} (this can take several minutes on an older Mac)…"
compile x86_64 &
intel_job=$!
compile arm64 &
apple_job=$!
broken=()
wait $intel_job || broken+=(x86_64)
wait $apple_job || broken+=(arm64)
for chip in $broken; do
  print "\nFor $chip:"
  grep -A3 "error:" "$WORK/log-$chip" || cat "$WORK/log-$chip"
done
(( $#broken == 0 )) || fail "The app did not compile. Please send the lines above."
"$TOOLS/usr/bin/lipo" -create "$WORK/SimpleCut-x86_64" "$WORK/SimpleCut-arm64" -output "$NEW/Contents/MacOS/SimpleCut"

print "Making the icon…"
for size in 16 32 128 256 512; do
  sips -z $size $size "$WORK/icon.png" --out "$WORK/icon.iconset/icon_${size}x${size}.png" > /dev/null
  sips -z $((size * 2)) $((size * 2)) "$WORK/icon.png" --out "$WORK/icon.iconset/icon_${size}x${size}@2x.png" > /dev/null
done
iconutil -c icns "$WORK/icon.iconset" -o "$NEW/Contents/Resources/AppIcon.icns"

print "Signing…"
xattr -cr "$NEW"
codesign --force --sign - "$NEW" 2> /dev/null
codesign --verify --strict --all-architectures "$NEW" || fail "The app could not be signed."
ARCHS=$("$TOOLS/usr/bin/lipo" -archs "$NEW/Contents/MacOS/SimpleCut")
[[ " $ARCHS " == *" x86_64 "* && " $ARCHS " == *" arm64 "* ]] || fail "The app does not contain both versions (found: $ARCHS)."
print "Contains: $ARCHS"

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
