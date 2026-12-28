#!/bin/zsh
# Builds SimpleCut.app and SimpleCut.dmg on the Desktop. Run with:  zsh build-simplecut.zsh
# Needs only Apple's Command Line Tools. Add --no-test to skip the self-test.
setopt err_exit no_unset pipe_fail

fail() { print -u2 -- "\nSTOPPED: $1"; exit 1 }

TOOLS=/Library/Developer/CommandLineTools
[[ -x $TOOLS/usr/bin/swiftc ]] || fail "Apple's Command Line Tools are missing. Run:  xcode-select --install"
export DEVELOPER_DIR=$TOOLS

# Use the newest installed SDK that supports both Intel and Apple silicon. Apple lists the latter as arm64 or arm64e.
SDK=""
for candidate in $TOOLS/SDKs/MacOSX<->.<->.sdk(NnOn/) $TOOLS/SDKs/MacOSX.sdk(N); do
  found=$candidate/usr/lib/swift/Swift.swiftmodule
  if [[ -e $found/x86_64-apple-macos.swiftinterface ]] \
    && [[ -e $found/arm64-apple-macos.swiftinterface || -e $found/arm64e-apple-macos.swiftinterface ]]; then SDK=$candidate; break; fi
done
[[ -n $SDK ]] || fail "No installed macOS SDK supports both Intel and Apple silicon Macs. Update the Command Line Tools in Software Update."

APP="$HOME/Desktop/SimpleCut.app"
DMG="$HOME/Desktop/SimpleCut.dmg"
if [[ -e $APP ]]; then
  [[ $(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null) == app.simplecut.SimpleCut ]] \
    || fail "There is already something else called SimpleCut.app on the Desktop. Move it first."
  pgrep -qf "$APP/Contents/MacOS/SimpleCut" && fail "SimpleCut is open. Quit it, then run this again."
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/simplecut.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/src" "$WORK/icon.iconset" "$WORK/disk/SimpleCut.app/Contents/MacOS" "$WORK/disk/SimpleCut.app/Contents/Resources"
NEW="$WORK/disk/SimpleCut.app"

