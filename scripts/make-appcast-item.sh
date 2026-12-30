#!/bin/zsh
# Sign a release DMG with Sparkle and write its appcast entry.
# Usage: scripts/make-appcast-item.sh <dmg>
#
# Reads the version, build and minimum macOS from the Ember.app inside the DMG, signs the DMG with
# Sparkle's sign_update (private key in the login Keychain, account "ember"), and writes:
#   dist/appcast-item-<version>-<build>.xml   the <item> only
#   dist/appcast.xml                          the full feed from site/appcast.template.xml
#   site/downloads/<version>/from-<build>.delta   the change from the live release, which site/appcast.xml records
# EMBER_FEED_BASE overrides the host (a local test server). The enclosure URL is ${EMBER_FEED_BASE:-https://ember.cohencool.workers.dev}/downloads/<version>/Ember.dmg.
#
# sign_update: $SIGN_UPDATE, else Sparkle's artifact in build/ or Xcode's DerivedData (build Ember once first).
set -euo pipefail
cd "$(dirname "$0")/.."

dmg=${1:?usage: scripts/make-appcast-item.sh <dmg>}
[[ -f "$dmg" ]] || { echo "error: $dmg not found." >&2; exit 1; }
dmg=${dmg:A}
template=site/appcast.template.xml

sign_update=${SIGN_UPDATE:-}
if [[ -z "$sign_update" ]]; then
  for candidate in build/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update(N) \
    build/measure/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update(N) build/release/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update(N) $HOME/Library/Developer/Xcode/DerivedData/Ember-*/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update(N); do
    sign_update=$candidate
    break
  done
fi
[[ -n "$sign_update" && -x "$sign_update" ]] || {
  echo "error: sign_update not found. Build Ember once so SwiftPM fetches Sparkle, or set SIGN_UPDATE." >&2
  exit 1
}

tmp=$(mktemp -d)
mnt=$tmp/new
detach() { hdiutil detach "$1" -quiet 2>/dev/null || hdiutil detach "$1" -force -quiet 2>/dev/null || true }
cleanup() {
  detach "$mnt"
  detach "$tmp/old"
  rm -rf "$tmp"/*.dmg
  rmdir "$tmp"/*(N/) "$tmp" 2>/dev/null || true
}
trap cleanup EXIT
attach() { mkdir "$2" && hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$2" "$1" >/dev/null }
attach "$dmg" "$mnt"
plist="$mnt/Ember.app/Contents/Info.plist"
[[ -f "$plist" ]] || { echo "error: Ember.app/Contents/Info.plist not found in $dmg." >&2; exit 1; }
read_plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist"; }
version=$(read_plist CFBundleShortVersionString)
build=$(read_plist CFBundleVersion)
min_system=$(read_plist LSMinimumSystemVersion)

sign() {
  "$sign_update" --account "${SPARKLE_ACCOUNT:-ed25519}" -p "$1" | grep . \
    || { echo "error: sign_update gave no signature for $1." >&2; return 1; }
}

# The app people run now comes from the live feed, checked against its own signature.
live=site/appcast.xml
live_value() { sed -n "s/.*$1.*/\\1/p" "$live" | head -1 }
old_build=$(live_value '<sparkle:version>\([0-9]*\)<')
(( old_build < build )) || { echo "error: build $build is not newer than the live build $old_build." >&2; exit 1; }
curl -fsSL "$(live_value '<enclosure url="\([^"]*\)"')" -o "$tmp/old.dmg"
"$sign_update" --account "${SPARKLE_ACCOUNT:-ed25519}" --verify "$tmp/old.dmg" "$(live_value 'sparkle:edSignature="\([^"]*\)"')"
attach "$tmp/old.dmg" "$tmp/old"
delta=site/downloads/$version/from-$old_build.delta
mkdir -p "${delta:h}"
rm -f "$delta"
"${sign_update:h}/BinaryDelta" create "$tmp/old/Ember.app" "$mnt/Ember.app" "$delta"
delta_signature=$(sign "$delta")
delta_length=$(stat -f %z "$delta")
cleanup
trap - EXIT

signature=$(sign "$dmg")
length=$(stat -f %z "$dmg")
pubdate=$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')
base=${EMBER_FEED_BASE:-https://ember.cohencool.workers.dev}
url="$base/downloads/$version/Ember.dmg"

mkdir -p dist
feed=dist/appcast.xml
item=dist/appcast-item-$version-$build.xml
sed -e "s|{{BASE}}|$base|g" -e "s|{{VERSION}}|$version|g" -e "s|{{BUILD}}|$build|g" -e "s|{{PUBDATE}}|$pubdate|g" \
  -e "s|{{URL}}|$url|g" -e "s|{{LENGTH}}|$length|g" -e "s|{{ED_SIGNATURE}}|$signature|g" \
  -e "s|{{MIN_SYSTEM}}|$min_system|g" -e "s|{{DELTA_URL}}|$base/${delta#site/}|g" -e "s|{{DELTA_FROM}}|$old_build|g" \
  -e "s|{{DELTA_LENGTH}}|$delta_length|g" -e "s|{{DELTA_SIGNATURE}}|$delta_signature|g" "$template" >"$feed"
sed -n '/<item>/,/<\/item>/p' "$feed" >"$item"
if grep -q '{{' "$feed"; then
  echo "error: unfilled placeholder in $feed." >&2
  exit 1
fi

echo "Ember $version ($build), macOS $min_system+, $length bytes, $delta_length from build $old_build"
echo "Wrote $item and $feed"
echo "To publish: copy $feed to site/appcast.xml and the DMG to site/downloads/$version/Ember.dmg, then deploy."
