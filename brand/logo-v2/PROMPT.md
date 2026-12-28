# Glass icon prompt

Replace the six bracketed parts. Keep the edge color lighter than black, or the icon disappears on a dark Dock.

```text
Premium macOS app icon artwork, square 1:1, full-bleed: the background fills the whole canvas to every edge. No rounded tile, frame, border or mockup.

Subject: [SUBJECT], as one plump, softly rounded object made of thick polished glass. It is centered, seen straight on, and fills about 78 percent of the canvas height. The silhouette is simple and bold enough to recognise at 32 pixels.

Material: exactly two layers. The outer layer is deep translucent [GLASS COLOR] glass. Inside it sits one simple luminous [CORE COLOR] core, [CORE SHAPE], which is the only light source and glows softly through the glass. One broad soft highlight on the upper left. Clean smooth edges, few reflections.

Background: a smooth, empty gradient, [BACKGROUND MID COLOR] in the middle falling to [BACKGROUND EDGE COLOR] at the corners. It is clearly lighter than black at every edge. A soft halo in the core's own color sits behind the object, with no other light color anywhere in the scene.

Finish: soft studio light, rich limited palette, perfectly smooth gradients, the restraint of an Apple Design Award winning indie Mac app. No text, letters, watermark, sparkles, particles, smoke or lens flare.
```

Ember's values: a glowing ember shaped like a rounded teardrop with a gentle tip / ember orange to deep red / cream-gold / a smaller teardrop of the same shape / warm russet brown / deep mahogany.

Run it with `gemini-image-gen --aspect 1:1 --size 1K --out icon.png --prompt "..."`. To match Ember more closely, add `--ref design/icon/ember.png` and say "match the material and lighting of the attached icon, not its shape".
