# Liquid Glass adoption — Spec

Status: implemented 2026-12-21 (G0–G6, from `d274fa3`; see §4). Follows `ui-overhaul.md`. Reference: Apple, "Adopting Liquid Glass" and "Applying Liquid
Glass to custom views". Screenshots: `docs/specs/liquid-glass/` (gitignored, Syncthing only).

## 1. Why the app looked flat

SwiftPM's new default build system (Swift 6.4) links with `-target arm64-apple-macos15.0`, which stamps the binary's
`LC_BUILD_VERSION` with `sdk 15.0` although it compiles against the 27.2 SDK. macOS reads that stamp and runs the app in its
pre-26 look. Check: `vtool -show-build dist/Latent.app/Contents/MacOS/Latent`.

## 2. Decisions (made with the user)

1. **Minimum macOS 26.** Fixes the stamp without linker flags and needs no untestable macOS 15 fallback.
2. **Docked native inspector** (`.inspector`) instead of the floating card: resizable, hideable, glass from the system.
3. **App icon: later.** No icon or asset-catalog work here. The build stays Command Line Tools-only.
4. **No `backgroundExtensionEffect`:** mirrored fake image content next to the photo being edited is misleading.
5. **Amber** only on state: switches, selected segments, slider fill, active toolbar toggles, Develop. Pop-up menus are neutral.
6. Light Table header needs trailing padding ("1 frame" touched the column edge).

## 3. Phases (one commit each)

Every phase: `swift build`, `swift test`, bundle, screenshots.

- **G0 Build fix.** Package and Info.plist minimum 26; `bundle-app.sh` fails if the stamped SDK is below 26; README.
- **G1 Full-window canvas.** The Metal view fills the window behind the chrome; Fit centres the photo in the clear area.
  The mapping (fit, zoom, pan, split, reticle, clicks) is `FilmSimCore/ViewportLayout`, unit-tested; zero insets must equal
  the old behaviour. The split position was first a fraction of the clear area; since changed to a fraction of the photo, so it moves with it.
- **G2 Sidebar, inspector, toolbar.** Remove painted backgrounds; `.inspector` with a persisted toggle; toolbar groups;
  system `.glassProminent` Develop; Light Table header padding.
- **G3 Floating panels.** `glassEffect` for the strip tray, histogram, microscope, capsules. Section cards stay plain fills
  (no glass on glass).
- **G4 Controls.** Tint per decision 5, segmented controls fill their row, slider knob turns to glass while dragged.
- **G5 3D cutaway window.** Same treatment.
- **G6 Checks.** Contrast over bright photos, Reduce Transparency, Increase Contrast, redraw cost, docs.

## 4. Outcome and deviations

- **G3 and G4 are one commit:** they change the same views.
- **Two ambers.** The system draws white text on selected segments and active toolbar toggles, which is hard to read on the
  accent amber, so those use the darker `DarkroomTheme.amberFill`. Develop keeps the bright amber with dark text.
- **The inspector button is a plain button,** not a toggle, so it doesn't stay lit; it matches the system's sidebar button.
- **Slight dark tint on floating glass, dark section cards, brighter secondary text.** Measured on screenshots over a photo
  pushed +3 EV (worst case): inspector labels 3.4:1 → 5.9:1, value readouts 2.4:1 → 4.1:1; over the normal photo the readouts
  went from about 3:1 to 10:1.
- **Slider knob:** a `.clear` `NSGlassEffectView` replaces the drawn knob while dragging.
- **The develop pill's custom style is gone.** `ui-overhaul.md` §4 blamed the toolbar for flattening prominent buttons; the
  cause was the wrong SDK stamp.
- **3D Capture** now crops to the area no panel covers, so the PNG matches what used to be the canvas.
- **Redraw cost:** 600 scripted pan frames, old build and new build alternating, three runs each: both 60 fps, median frame
  20.07 ms, p99 30.11 ms.
- **Reduce Transparency** checked by forcing SwiftUI's environment value in a scratch build (panels turn opaque). **Increase
  Contrast was not tested**: it is a system-wide setting.
- **Layered app icon:** done afterwards with `scripts/make_icon.py` (`Assets/AppIcon.icon`, compiled `Assets/Assets.car`).
- **Not done:** an amber app accent for the Light Table selection, which that asset catalog would allow.
