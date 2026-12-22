# Ember

Mac menu bar circadian display app plus the Worker in `site/`. Design: `docs/design/DIRECTION.md`. Analytics: `docs/analytics.md`.

- Run tests only through `xcodebuild`; a bare `xctest` run changed a real monitor's brightness. Never start `EmberUITests` while the Mac is locked.
- Use `/opt/homebrew/bin/xcodegen`; the first one on PATH generates a broken project.
- 6500K Day restores the saved display profile, never a flat ramp. Other phases multiply saved gamma on `DisplayEngine`'s serial queue, with `flush()` on exit.
