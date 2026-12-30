#!/bin/zsh
# Prod site deploy for Ember. Guardrails 9+10: Stripe HOLD + live DMG hash after upload.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
STRIPE_HOLD_FILE="$ROOT/STRIPE_HOLD" bash "$ROOT/scripts/guardrails/check-stripe-hold.sh" Ember
[[ -f dist/Ember.dmg ]] || { echo "Run scripts/package.sh first." >&2; exit 1; }
# Prefer the packaged DMG checks before upload (no live yet).
bash "$ROOT/scripts/guardrails/check-dmg-release.sh" dist/Ember.dmg --skip-live
mkdir -p site/downloads
cp dist/Ember.dmg site/downloads/Ember.dmg
python3 "$ROOT/scripts/check-site-downloads.py" site
(cd site && npx wrangler deploy "$@")
LIVE_URL="${LIVE_DOWNLOAD_URL:-https://ember.cohencool.workers.dev/downloads/Ember.dmg}"
bash "$ROOT/scripts/guardrails/check-dmg-release.sh" dist/Ember.dmg --live-url "$LIVE_URL"
# Sparkle can only name, and so unpack, a delta that comes with a type. Without one everybody gets the full download.
delta=$(sed -n 's/.*<enclosure url="\([^"]*\.delta\)".*/\1/p' site/appcast.xml)
if [[ -n "$delta" ]]; then
  for wait in 0 5 15 30; do
    sleep $wait
    type=$(curl -fsSI "$delta" | tr -d '\r' | sed -n 's/^content-type: //Ip')
    [[ -z "$type" ]] || break
  done
  [[ "$type" == application/octet-stream ]] || { echo "deploy-site: FAIL — $delta is served as '${type:-nothing}'" >&2; exit 1; }
fi
echo "deploy-site: ok"
