# Ember design direction

The app follows **Shade** (2026-12-29), below. The site and the app icon still follow **Coal** (2026-11-25), after it.

## Shade: the app

**Idea:** a window with a shade. The light under it is the light on your screen: white by day, tungsten in the evening, ember at night, red in Darkroom. Pulling the shade down makes the light warmer.

**The only color is the light.** Everything else is warm neutral (`Look` in `Ember/Panel/Look.swift`), in light and dark. The amber accent is for system controls only, such as switches and links. No gradients except the light, no uppercase, no chrome, no posters.

- **Light:** `LightField` computes it from the temperature, with a film-like roll-off. Never paint it by hand. It leaves out the display's extra blue cut, which reads as mustard in a picture.
- **Panel:** 272 x 264. One glance (what the light is and until when), one control (the shade), one button (pause, resume, or the step that is missing). Anything else goes to Settings.
- **Not Ember's screen** (paused, off, a color app): the light is out. While paused, the shade waits where the light will return.
- **Kelvin** shows only on hover, during a drag and while a warmth is held. A tick marks where the schedule has the edge.
- **Settings:** rows on raised sections. Selection is neutral: a raised segment or an ink outline, never a colored block.
- **Setup:** the shade falls from day to night once. With Reduce Motion it is already down.
- **Notes** stay dark in both appearances, so they are legible over any window.
- **Type:** the system font, sizes 11 to 14, and 20 for the one heading in Setup.

`ScreenRenderTests` checks contrast, names, sizes and the drag. Pictures are in `2026-12-29-shade/`. The prototypes that lost are in `2026-12-29-prototypes/`.

# Coal: the site and the icon (2026-11-25)

This replaces every earlier direction for the site and the app: "follows Dockset" (2026-10-05), "The last light" (`.redesign/BRIEF.md`, 2026-10-15), Horizon (`2026-11-04/DIRECTION.md`) and the E Dither sky site pick (`2026-11-21-redesigns.md`, round 3). Those files stay as history. The B Night window panel behaviour (24-hour dial, scrub to preview, VoiceOver slider) carries over unchanged; only its dress changes.

**Mood:** banked coals after midnight, because Ember works in the dark hours and its mark is exactly that: a dark disc with one lit edge.

**Signature:** the Ember mark as a real chrome object. On the site it is a raymarched chrome lens with the mark's ember crescent inlaid on its face, tumbling over four rows of giant capitals and casting its own shadow on the coal. The crescent is the only warm light on the page.

**What makes it unmistakably Ember:** cover the word "Ember" and the page still shows a dark disc with one ember crescent, the shape of the default menu bar icon. No competitor's mark is a phase disc, and no other Cohen product (Aftersay's Newsreader on dark red, Waive's Sunlit Clay and gold) uses coal and ash with a single moving ember.

## Palette

One ground, one ink, one ember. Text is 4.5:1 or better on its ground.

| Token | Hex | Use | Contrast |
|---|---|---|---|
| Coal | `#1A1512` | ground | |
| Ash | `#EFE4D6` | ink, and the inverted closing ground | 14.6:1 on Coal |
| Ash 2 | `#B3A694` | secondary text on Coal | 7.6:1 |
| Coal 2 | `#5E5249` | secondary text on Ash | 6.0:1 |
| Ember | `#CC6437` | the crescent; one accent per screen | 4.7:1 on Coal |
| Burnt | `rgb(9 4 2)` | the chrome's shadow, a burnt tint of Coal, never grey | |

The chrome mirrors a pale studio above (warmed a touch toward Ash) and the page below: Coal with the real Ash letters, so every down-facing surface carries the headline.

## Type

The system stack (`system-ui, -apple-system, "SF Pro Display", "Helvetica Neue", Helvetica, Arial, sans-serif`) for everything, display and body, on the site and in the app, per AGENTS.md's "native system typography". Site display is 700, tracking −0.052em (Kron's Inter Tight ran −0.045em; SF Pro Display Bold is wider, so it is pulled in further), kerning restored pair by pair from a canvas measure. The app's posters use SF Pro heavy (800) at the same tracking, because AppKit renders the bold cut lighter at poster sizes. No web fonts.

## Site

- **Build:** a faithful port of Kron to one plain ES module (`site/kron.js`, `// @ts-check`, typechecked by `tsc --noEmit` from `site/tsconfig.json`). The site keeps no build step and the `ember` Worker still serves `site/` as static assets. Why not Vite + React: React would be the page's only dependency (~45 KB gzipped for one hero), and a build step would change `scripts/deploy-site.sh`, `check-site-downloads.py` and the Worker's asset directory, which are release paths. The Kron effect body is framework-free DOM and WebGL, so the port copies it line for line; only the render function became a template.
- **Hero (Kron, made Ember's):** nav "Ember" left; How it works, FAQ, Buy Ember for $9 right (FAQ drops under 640 px). Rows: YOUR MAC / WARMS / & DIMS / AFTER SUNSET. The note, one fact: "A Mac menu bar app for macOS 14 or later, $9 once."  On phones and portrait tablets the headline stacks one word per row. Kept from Kron: desktop layout, type scale and fitting, the kerning fix, the 10.4 s seven-point loop, the 90 ms low-pass, lean, spin and flip timings, letter springs (170 / 15, 0.07em, 17°), shadow constants, pointer follow and press-spin, 1.5 DPR cap with scissoring, pause off screen and in hidden tabs, the reduced-motion single frame and the no-WebGL fallback. Changed: words, colours, display face and tracking, and the form (six petals became the Ember lens; lean still 9°–42°).
- **Below the hero,** each section a different kind of thing:
  1. **See your screen at any hour** (`#curve`, Coal): one fitted clock readout inked live in Ember's real white for that minute (`site/curve.js`, the playground's port of the app curve), over a full-width band of the day's whites with a range input. Drag or use the arrow keys; the readout says phase, kelvin and brightness. Sample day: Brunswick, GA, Standard night.
  2. **Pick your night strength** (Coal): Gentle, Standard and Deep as three giant edge-to-edge rows, each filled with that night's real white, kelvin and dim in small type.
  3. **Stays out of your way** (Coal raised): the real panel render (`assets/panel.webp`, the night state in dark, drawn at 3x with `ImageRenderer`) beside a ruled ledger: Pause, True color apps, f.lux and Night Shift, The shade, Location.
  4. **$9 once** (`#get`, Ash, inverted): "$9 ONCE" fitted margin to margin in Coal with the app icon beside it, buy and download buttons, the facts line and disclaimer; install steps appear after Download.
  5. **Questions** (`#faq`) then the footer with the mark, back on Coal.
- Imagery: only the app icon is generated. Every other section shows the product's own light. The OG card is a render of the hero itself (`assets/og.png`), which is the honest picture of the page.

## Icon

A glowing ember inside a drop of deep red glass, on warm russet brown. The master is `design/icon/ember.png`, made with Gemini image generation (2026-12-27); the prompt is in `brand/logo-v2/PROMPT.md`. `scripts/make-icon.py` cuts every size from it. The default menu bar icon and the site hero keep the crescent.

## Checks this direction must pass

Contrast above, no horizontal scroll at 320 px, one calm finished frame under reduced motion, a finished page without WebGL. Results and screenshots are recorded at the end of this file.

## Results (2026-11-25)

Site: renders at 1440, 390 and 320 with `scrollWidth` equal to the viewport. Under reduced motion the hero draws one still frame (two screenshots 1.5 s apart are byte-identical). With WebGL stubbed out the static headline and note show with no errors. Every text/ground pair clears 4.5:1 (`site/qa/hero-media.test.mjs`). `tsc` (strict, checkJs) passes on `kron.js` and `main.js`. Screenshots are in `2026-11-25-coal/site/`.

App: build and tests pass. Details, screenshots and limits are in `app-coal-results.md` and `2026-11-25-coal/app/`. Shade has since replaced that app design.

Not checked: Safari or WebKit, real phones, a weak GPU, the app lens running live in a window (frame rate and spring feel), and VoiceOver on the new app headers.

Construct review, round 1 (fresh scorer, screenshots only): 3/3/2/3/3/2/2/3/2/2/2/3, so it did not pass. Acted on: the lens became smoked chrome with no studio rigging bars, on the site and in `EmberLens.metal`, so it reads as the mark (dark disc, one lit crescent). Footer links grew to 24 px targets. Left as the brief requires: Kron's layout (the note under the lens's path, the phone's type at the foot with open coal above, no hero button since the nav's last link is the buy link) and the support email. Round 2 was not run. Still open: a second picture of the product below the hero (Nights repeats the giant-caps move) and depth outside the hero.
