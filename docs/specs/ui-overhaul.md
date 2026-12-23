# UI overhaul (Photomator-style, "more Mac") — Spec

Status: implemented 2026-12-21 (Phases 0–6, from `dd253e8`; see §4 for deviations). Before/after screenshots:
`docs/specs/ui-overhaul/baseline/` and `after/` (gitignored, Syncthing only). Reference: Photomator's Mac editor (unified toolbar, floating inspector with
per-section reset and switches, preset strip with live thumbnails, floating histogram). Mockups:
`docs/specs/ui-overhaul/mockups/main-window.html` and `cutaway-window.html`. Their `.jpg` images are gitignored, so they move
between machines through Syncthing only; regenerate them with `filmsim-cli render samples/sampleiPhone.dng --grain-mode none
--stock <id>` if missing.

## 1. Decisions (made with the user)

1. **Accent:** amber (`#F2AB40`, today's `DarkroomTheme.amber`) is the app's single accent, set once at the root with `.tint`.
   Use it only for state: selection, switches that are on, slider fill, the Develop button, the active toolbar toggle. Not for
   section titles, labels or decoration.
2. **Bottom strip:** film stocks with live thumbnails of the active frame, grouped by kind, plus a Recipes group.
3. **Light Table:** a native collapsible sidebar (not a separate grid browser).
4. **Section switches:** only Halation, DIR Couplers and Grain get an on/off switch. Every section gets reset ↺ and a collapse
   chevron.
5. **3D cutaway:** stays a separate window. Restyled to match, plus two new features: a frame locator (click to move the reticle)
   and a Capture button (save the current 3D view as PNG).

## 2. Constraints

- **Command Line Tools-only build.** `swift build` must keep working without Xcode, so no `@State`, `@AppStorage` or other macro
  property wrappers. UI state (collapsed sections, sidebar visibility, strip visibility, hint shown) lives on
  `DarkroomViewModel` (`@Observable`), persisted through `UserDefaults` where it should survive relaunch. Try any new
  property wrapper in a CLT build before relying on it.
- **Deployment target stays macOS 15** (26 since `liquid-glass.md`). Native toolbars and sidebars get the system glass on macOS 26+ by themselves. Any
  explicit glass API (`glassEffect` etc.) goes behind `#available(macOS 26, *)` with a material fallback.
- **No behaviour changes** outside what a phase names: every menu command, shortcut, context menu, drag-and-drop target, undo
  step and catalog write must work as before. Rendering code (`FilmSimCore`, `RenderWorker`) is untouched except in Phase 3
  (strip thumbnails) and Phase 5 (histogram).
- **Typography:** system font. Section titles 12.5 pt semibold; labels 11.5 pt; values right-aligned with
  `.monospacedDigit()`. No uppercase headers, no monospaced body text (keep monospace only where it aids reading, e.g. the
  microscope scale bar).

## 3. Phases (one commit each; each checked before the next)

Every phase: `swift build` (CLT), `swift test` (85/85 at the start), `scripts/bundle-app.sh`, screenshots of the main window
and the 3D window compared with `docs/specs/ui-overhaul/baseline/`, and a hand-test list for the user.

### Phase 0 — Spec, baseline, file split
- This spec; baseline screenshots in `docs/specs/ui-overhaul/baseline/` (gitignored PNGs).
- Split `Sources/Latent/DarkroomViews.swift` (1,412 lines) into `Views/` files by component, moving code without editing it:
  root + drop handling, Light Table sidebar, viewport toolbar, grain microscope panel, telemetry bar, inspector, shared
  controls (`InspectorGroup`, `SliderRow`, theme). `private` types that are now used across files become `fileprivate` →
  internal; nothing else changes.
- Accept: the build output is identical in behaviour; screenshots match the baseline.

### Phase 1 — Window and toolbar
- Native `.toolbar` with unified style; `navigationTitle` = frame name, `navigationSubtitle` = `W × H · stock · readout`.
- Items: sidebar toggle; Before/After and Split; zoom (− slider +, with Fit/100%/200% in its menu and the existing ⌘0/1/2);
  Grain Microscope and 3D toggles; History (popover); Export; "…" menu (Copy/Paste/Reset Settings, Save Recipe, Import
  Add-on, add-on folder actions); prominent amber **Develop** (becomes Cancel while developing).
- Remove `ViewportToolbar` and `TelemetryStatusBar`. Develop and batch-preview progress: a floating capsule at the bottom of the
  canvas with Cancel. Status notices: the same capsule, fading after a few seconds. GPU name, proxy size, GPU ms and crystal
  count: an optional info overlay (View menu, off by default).
- Remove the Develop/Export buttons at the bottom of the inspector.

### Phase 2 — Inspector
- Floating panel (rounded, inset from the window edge). Top: active-stock menu (kind chip, name, ISO).
- Sections: Print & Scan; Exposure & Light; Halation (switch); DIR Couplers (switch); Development (push/pull, exhaustion,
  reciprocity); Grain (switch = preview grain Fast/Off). Each header: title, ↺ (resets that section to defaults, one history
  step), chevron. Collapsed state on the model, persisted. Footer: Reset All + "…".
- Halation switch: off sets the strength to 0, and so does dragging it to 0; on restores the last strength in the photo's history.
  Its rows stay usable while it is off.
  DIR switch = `enableDIR`. Grain switch = `previewGrainMode`.
- Slider: `NSViewRepresentable` around `NSSlider` with a custom `NSSliderCell` (thin track, small knob, no tick marks, optional
  gradient track), native keyboard and accessibility, double-click label to reset. Gradient tracks: Exposure dark→light, Scene
  Light cool→warm, Tint green→magenta. Step snapping is done in the binding, not by `NSSlider` ticks.
- Section-specific rows (Callier Q for B&W, slide light table for E-6, LUT input, print viewing light) stay in Print & Scan.

### Phase 2b — 3D cutaway window
- Unified toolbar: title "Emulsion Cutaway", subtitle `stock · N × N µm at x%, y%`; Emulsion Stage segmented control in the
  centre; camera presets as three icon buttons; Capture (PNG save panel, renders the current view offscreen at window size);
  inspector toggle.
- Inspector reuses the Phase 2 components: Patch (Size with a one-line caption, which turns amber with the capped/high-density
  warning; Explode Layers), Show (three switches), Patch Stats.
- Frame locator: bottom-left floating thumbnail of the active frame (Light Table thumbnail) with the patch marked; click/drag
  moves the reticle via `setMicroscopePoint`.
- Orbit hint capsule fades after 4 s or the first drag.

### Phase 3 — Film stock strip
- Below the canvas, beside the inspector; collapsible. Groups: RAW (passthrough), B&W, Color Neg, Cinema, E-6, User stocks,
  Recipes. Colour-coded vertical group tags. Click = select stock (one history step); recipes apply as today.
- Thumbnail = active frame rendered with the current settings and that stock (recipes: the recipe's settings), about 200 px
  long edge, grain off. Render only visible thumbnails, after edits settle (debounce), lowest priority, cancelled by new edits;
  cache per frame + stock + settings hash. Must not slow live slider rendering: measure with all 64 pack profiles installed.
- The Film Stock card list leaves the inspector; add-on import/folder/reload move to the "…" menu.

### Phase 4 — Light Table sidebar
- Native sidebar (`List` with sidebar style, full-height with the window buttons inside). Rows: thumbnail, name, `W×H · stock`,
  a dot for developed frames, dimmed offline frames. Same context menu, drop target, selection and keyboard behaviour.
  "Open RAW…" and "HDR Test Chart" move to the File menu / toolbar.

### Phase 5 — Canvas overlays
- Floating histogram (top-left, toggle in View menu) computed from the display texture on the GPU, updated after each render.
- Grain Microscope becomes a floating panel over the canvas (top-right) instead of the 356 px column; reticle unchanged.
- Drop-zone and error banners restyled; Settings window becomes a sectioned `Form`.

### Phase 6 — Polish
- VoiceOver labels for icon-only buttons and custom sliders; README screenshots redone (no people, per the repo rule);
  HANDOFF and README updated.

## 4. Outcome and deviations

- **Phase 2 moved the stock list out early.** The Film Stock card list left the inspector in Phase 2 (the stock menu replaced
  it), not Phase 3; its context actions went to the inspector's "…" footer and later to the strip's context menus. The
  inspector's Recipes section was removed in Phase 3 (strip + toolbar "…" menu cover it).
- **Superseded in part by `liquid-glass.md`** (minimum macOS 26, docked inspector, system Develop button, glass panels).
- **Develop pill** uses a custom `ButtonStyle`: the macOS 26+ toolbar restyles `.borderedProminent` / `.glassProminent` into a
  plain glass button.
- **No RAW / passthrough strip group:** `passthrough` is a CLI stock, not an installed one; the Before toggle shows the scan.
- **Sidebar selection colour is the system accent, not amber.** An app accent needs `NSAccentColorName` + a compiled asset
  catalog (`actool`, Xcode only); a hand-drawn highlight would lose the native list's keyboard and VoiceOver behaviour.
- **Grain switch** toggles preview grain only and does not dim its rows: Grain Scale and Micro-DIR still apply to Develop. Develop and Export
  always render crystals (none at Grain Scale 0). The switch isn't part of a photo's edit or history.
- **Zoom:** 100% is one pixel of the full-resolution photo, after its crop, per screen pixel (so half a point on a Retina display). It means the same
  before and after Develop; before it, 100% enlarges the 1,400 px preview. Fit is the smallest zoom and always centred. The largest is 12 × Fit, or
  200% where that is more, for the slider, − / +, pinch and scroll alike.
- **Shutter Time** (Development, when it isn't taken from EXIF) runs in third stops from 1/32000 s to 2 min. A saved time in between or beyond is kept
  until the slider is moved.
- **README** has no UI screenshots (only rendered spreads), so none were redone; the add-on instructions were updated. Adding a
  UI screenshot is left to the user (the sample shows a licence plate; public images must have no people and blurred plates).
- **Measured:** strip thumbnails 2–4 ms each on a 320 px session (65 stocks installed), only visible ones render, after edits
  settle. Histogram: CI downscale to ~256 px + CPU binning, recomputed 120 ms after the displayed image changes.
- **Accessibility:** every app control has a VoiceOver name (checked by walking the AX tree of both windows; the only unnamed
  elements are system window buttons and scroll-bar parts).
