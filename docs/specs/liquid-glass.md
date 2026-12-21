# Liquid Glass adoption — Spec

Status: in progress (2026-12-21). Follows `ui-overhaul.md`. Reference: Apple, "Adopting Liquid Glass" and "Applying Liquid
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
  the old behaviour. The split position is a fraction of the clear area, so the divider can't get lost under a panel.
- **G2 Sidebar, inspector, toolbar.** Remove painted backgrounds; `.inspector` with a persisted toggle; toolbar groups;
  system `.glassProminent` Develop; Light Table header padding.
- **G3 Floating panels.** `glassEffect` for the strip tray, histogram, microscope, capsules. Section cards stay plain fills
  (no glass on glass).
- **G4 Controls.** Tint per decision 5, segmented controls fill their row, slider knob turns to glass while dragged.
- **G5 3D cutaway window.** Same treatment.
- **G6 Checks.** Contrast over bright photos, Reduce Transparency, Increase Contrast, redraw cost, docs.
