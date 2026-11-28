# Ember

Mac menu-bar circadian display app (`com.cohen.ember`, team `CU8NTJWQ43`, no App Sandbox, hardened runtime on, direct Developer ID + Sparkle 2.9.6, not App Store) + Cloudflare Worker `ember` (`site/`, no build step; Kron hero in `site/kron.js`). Design: `docs/design/DIRECTION.md` (Coal), `docs/website-design.md`, `docs/analytics.md`.

## Commands
```bash
xcodegen generate
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -scheme Ember -configuration Debug -destination 'platform=macOS,arch=arm64' build
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -scheme Ember -configuration Debug -destination 'platform=macOS,arch=arm64' test
(cd site && npx -p typescript tsc -p tsconfig.json)
(cd site && npx wrangler dev)
scripts/measure-runtime.sh [checkout] [--real-fade]
swift scripts/ax-audit.swift <pid>
```

## Non-derivable gotchas
- **Licensing:** `LicenseKit` (`from: 1.0.0`, private repo `cococool13/licensing`), buy `https://licensing.cohencool.workers.dev/buy/ember`, deep link `ember://activate?key=`. No valid license keeps true color.
- **Display engine:** 6500K Day is identity (restores saved display profile, never a flat ramp); other phases multiply saved gamma on `DisplayEngine`'s serial queue (`flush()` on exit). Quits f.lux and disables Night Shift while active. Photos, Preview, Figma, Photoshop, and user-selected apps get true color when frontmost. Screen/system wake snaps straight to current light (never fades from white).
- **Panel & design:** 340 × 365 pt (`PanelTests` fails at ≥760 pt). Coal tokens in `Theme.swift`; chrome lens (`EmberLens.metal`) appears only on Setup welcome (still frame on Reduce Motion); menu bar panel stays quiet (no lens, no springs). Default fallback location: Brunswick, GA.
- **Analytics (`docs/analytics.md`):** Anonymous PostHog (`Ember/Analytics.swift`, `activated` = `first_warmth`); keep `posthog-ios >= 3.85.3` (#857) and exception autocapture on (#551). Test crashes outside Xcode with `--posthog-test-crash`.
- **Release (Cohen-only):** `scripts/package.sh` → `scripts/make-appcast-item.sh dist/Ember-<ver>.dmg` (Sparkle Keychain account `ember`) → copy to `site/appcast.xml` & `site/downloads/<ver>/Ember.dmg` → `scripts/deploy-site.sh`.
