#!/bin/zsh
# Build a Developer ID–signed, notarized Ember.dmg at dist/Ember.dmg
# and copy it to site/downloads/Ember.dmg.
# Usage: scripts/package.sh [--skip-notarize]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

skip_notarize=0
case "${1:-}" in
  --skip-notarize) skip_notarize=1 ;;
  "") ;;
  *) echo "Usage: scripts/package.sh [--skip-notarize]" >&2; exit 1 ;;
esac

export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
notary_profile="${NOTARYTOOL_PROFILE:-AC_PASSWORD}"
if (( ! skip_notarize )) && ! xcrun notarytool history --keychain-profile "$notary_profile" >/dev/null 2>&1; then
  echo "Notarization profile unavailable: $notary_profile" >&2
  echo "Set NOTARYTOOL_PROFILE to an existing Keychain profile, or use --skip-notarize for a local signed build." >&2
  exit 2
fi

identity=$(security find-identity -v -p codesigning 2>/dev/null \
  | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)
[[ -n "$identity" ]] || {
  echo "No Developer ID Application identity in the keychain." >&2
  exit 1
}
team=$(printf '%s' "$identity" | sed -n 's/.*(\([A-Z0-9]*\))$/\1/p')

# Guardrail 10: refuse notarized prod packaging while Stripe HOLD exists.
if (( ! skip_notarize )); then
  STRIPE_HOLD_FILE="$ROOT/STRIPE_HOLD" bash "$ROOT/scripts/guardrails/check-stripe-hold.sh" Ember
fi

xcodegen_bin=/opt/homebrew/bin/xcodegen
[[ -x "$xcodegen_bin" ]] || xcodegen_bin=xcodegen
"$xcodegen_bin" generate
xcodebuild -project Ember.xcodeproj -scheme Ember -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath "$PWD/build/release" ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY="$identity" \
  CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM="$team" \
  OTHER_CODE_SIGN_FLAGS='--timestamp --options=runtime' \
  build

app="$PWD/build/release/Build/Products/Release/Ember.app"
[[ -d "$app" ]] || { echo "Release app missing at $app" >&2; exit 1; }

# Crash symbols for PostHog error tracking (skipped with a warning when no PostHog CLI key is set).
scripts/upload-dsyms.sh "$PWD/build/release" Ember
architectures="$(lipo -archs "$app/Contents/MacOS/Ember")"
[[ " $architectures " == *" arm64 "* && " $architectures " == *" x86_64 "* ]] || {
  echo "Expected a universal app; found architectures: $architectures" >&2
  exit 1
}
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")

# Nested code, deepest first: a bundle's seal covers what it contains, so Sparkle.framework's XPC services,
# Autoupdate and Updater.app are signed before the framework. Symlinks are skipped (they point at Versions/B).
# --preserve-metadata=entitlements keeps Sparkle's Downloader.xpc entitlements, as Sparkle's docs require.
nested_code() {
  find "$app/Contents" \( -type f -o -type d \) \( -name '*.dylib' -o -name '*.so' -o -name '*.framework' \
    -o -name '*.appex' -o -name '*.xpc' -o -name '*.app' -o \( -name Autoupdate -type f \) \) -print \
    | awk -F/ '{ print NF "\t" $0 }' | sort -rn | cut -f2-
}

sign_nested() {
  local file
  for file in ${(f)"$(nested_code)"}; do
    codesign --force --sign "$identity" --timestamp --options runtime --preserve-metadata=entitlements "$file"
  done
  codesign --force --sign "$identity" --timestamp --options runtime \
    --entitlements "$PWD/Ember/Ember.entitlements" "$app"
}

sign_nested
codesign --verify --deep --strict --verbose=2 "$app"

# A notarized Hardened Runtime app still needs resource access before it can prompt.
python3 - "$app" <<'PYTHON'
import plistlib
import subprocess
import sys
result = subprocess.run(["codesign", "--display", "--entitlements", "-", "--xml", sys.argv[1]],
                        check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
if plistlib.loads(result.stdout).get("com.apple.security.personal-information.location") is not True:
    raise SystemExit("Signed app is missing the required location entitlement.")
print("Signed app grants location resource access.")
PYTHON

mkdir -p dist
dmg="$PWD/dist/Ember-$version.dmg"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/Ember.app"
# create-dmg handles Finder layout and Retina background metadata.
# Keep the maintained tool local to the project and pinned for repeatable builds.
create_dmg="$PWD/build/tools/create-dmg/create-dmg"
if [[ ! -x "$create_dmg" ]]; then
  mkdir -p build/tools
  git clone --depth 1 --branch v1.3.0 https://github.com/create-dmg/create-dmg.git build/tools/create-dmg
fi
if python3 -c 'import PIL' >/dev/null 2>&1; then
  python3 scripts/make-dmg-background.py
else
  uv run --with pillow python3 scripts/make-dmg-background.py
fi
mkdir "$stage/source"
mv "$stage/Ember.app" "$stage/source/Ember.app"
"$create_dmg" --volname Ember \
  --background "$PWD/build/dmg-background.tiff" \
  --window-pos 200 120 --window-size 640 428 \
  --icon-size 96 --text-size 13 \
  --icon Ember.app 170 205 --hide-extension Ember.app \
  --app-drop-link 470 205 \
  --no-internet-enable \
  "$stage/Ember.dmg" "$stage/source"
mv "$stage/Ember.dmg" "$dmg"
codesign --force --sign "$identity" --timestamp "$dmg"

if (( skip_notarize )); then
  echo "Signed (not notarized): $dmg"
  exit 0
fi

xcrun notarytool submit "$dmg" --wait --keychain-profile "$notary_profile"
xcrun stapler staple "$dmg"
xcrun stapler staple "$app"
xcrun stapler validate "$dmg"
spctl --assess --verbose=2 --type execute "$app"
spctl --assess --verbose=2 --type install "$dmg"
# Guardrail 9: DMG primary-signature + codesign (live hash at deploy time).
bash "$ROOT/scripts/guardrails/check-dmg-release.sh" "$dmg" --skip-live
mkdir -p site/downloads
cp "$dmg" site/downloads/Ember.dmg
cp "$dmg" dist/Ember.dmg
# The Sparkle enclosure: scripts/make-appcast-item.sh "$dmg" signs it and writes dist/appcast.xml.
echo "Notarized: $dmg"
echo "Copied to site/downloads/Ember.dmg for wrangler deploy."
echo "Before site deploy: LIVE_DOWNLOAD_URL=... scripts/guardrails/check-dmg-release.sh dist/Ember.dmg"
