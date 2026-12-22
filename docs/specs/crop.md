# Crop & Tilt: Spec

Status: **implemented 2026-12-21** (`8c26a1d`, fixes in `af0aa12`; see §10). Tilt means rotation; flip / mirror stays out.
Builds on `light-table-grid.md`, `liquid-glass.md` and `catalog-phase3.md`.

Mockup: open `crop/mockups/crop.html` in a browser (`#crop`, `#horizon`, `#done` start in that state). It is clickable and uses the
geometry in §4. The photo and screenshots are gitignored; the photo's tilt was added for the mockup.

## 1. Goal

Crop, rotate and level a photo in the Darkroom. The crop shows everywhere the photo does, and can always be changed or removed.

Done when you can level a tilted sea horizon with one line, crop to 65:24, export, reopen the app a day later and get the full frame back.

"Tilt" here means rotating the picture. Perspective correction (keystone) is not included.

## 2. Decisions

1. **Where:** a **Crop & Tilt** card, first in the Darkroom inspector, because framing comes before film choices. It has two buttons,
   Crop (`R`, Lightroom's key) and Tilt to Horizon, plus a summary line. No toolbar button: the toolbar is already full on narrow windows.
2. **Crop is a mode.** The canvas shows the whole photo with a crop box, and the inspector shows only crop controls. The film can't be
   changed there, so a crop session is always one clean history step.
3. **The film is developed first and cropped afterwards**, like a negative in an enlarger. This is required, not a preference:
   `FilmPipeline.pxPerMm` takes film scale from the image size, so cropping the input would change grain, halation and sharpness. As a
   result the look and the grain pattern don't change when you crop, light outside the crop still causes halation inside it, and changing
   a crop needs no re-render.
4. **The crop is saved on the photo's edit, not in recipes.** Applying a film or recipe, or pasting settings, keeps each photo's own crop.
5. **Pixels are never written back** to photo files, and the crop never discards data.

## 3. Behaviour

### 3.1 Card at rest
- Buttons "Crop" and "Tilt to Horizon". Summary: "Full frame" or "3:2 · −3.4°", with the output size on the right.
- ↺ removes the crop as one history step ("Reset Crop & Tilt"), like every other section. Collapsible like the others.
- Disabled while no photo is open or it is loading.

### 3.2 Crop mode
- Enter with the button, `R`, or Darkroom ▸ Crop. If the inspector is hidden it opens, and is hidden again afterwards.
- Hidden during the mode: film strip, histogram, microscope panel and reticle. Compare is set to Film. Zoom, compare and microscope toolbar
  items are disabled, and so are their menu commands and keys. All return to how they were on exit.
- The photo is drawn rotated, fitted so all of it is visible. Outside the box it is dimmed to about 34%. Thirds grid; an 8 × 8 grid while
  the angle changes.

| Drag | Result |
|---|---|
| Corner or edge | Resize from the opposite corner or edge, keeping the ratio if one is set. With a ratio, edges grow both ways from the middle of the opposite edge |
| Inside the box | Move the box over the photo |
| Outside the box | Rotate |

- The box can never leave the photo. It stops at the edge and slides along it. Smallest side: 5% of the photo's long edge.
- Cursors: resize arrows on handles, open/closed hand inside, crosshair outside. Handles are grabbed within 18 pt.

**Aspect ratio:** Original (default), Free, 1:1, 5:4, 4:3, 3:2, 16:9, 65:24 (XPan), Custom.
- Custom shows two number fields that accept decimals, from 0.1 to 100, with neither side more than 10 times the other. An invalid entry goes
  back to the last valid one. The last custom ratio is remembered across launches.
- Choosing a ratio gives the largest box of that shape centred on the current box's centre. Original goes back to the full-frame centre.
  Free keeps the box.
- A new ratio takes the current box's orientation, portrait or landscape; typed custom numbers are used in the order given. Swap (`X`) turns the box on its side and
  keeps its size: near an edge it moves inwards, and it shrinks only if it is too large for the photo. Swapping again gives the box back. Swap is disabled for Original, Free and 1:1.

**Tilt:** slider −45° to +45° in 0.1° steps and an editable number field. Positive is clockwise. ⟲ 90° and ⟳ 90° turn the photo and carry
the crop content with it, and also turn a fixed ratio.
- Tilting shrinks the box just enough to stay inside the photo. Tilting back restores the size it had, until the crop is applied and opened again, because the size is always worked out
  from the last box set by hand (`base` in §5), not from the previous step.
- A number that is still being typed (ratio or angle) counts as soon as another control or the canvas is used, as a step of its own. Reset and Cancel drop it.

**Finishing**
- Done, Return or `R`: apply as one history step. Nothing is recorded if nothing changed.
- Cancel or Esc: back to how it was on entry.
- Reset: full frame, 0°, Original. Still in the mode, so it can be undone or cancelled.
- Opening another photo, switching tab, Develop, Export and quitting apply the crop first, then carry on.
- Paste, Reset Settings and opening the History popover also apply it first.

### 3.3 Tilt to Horizon
- Enter from the card at rest (this also enters crop mode), from the crop panel, or with `H` in crop mode.
- An amber line crosses the whole canvas with two open rings at 25% and 75% of the photo's width, at half height. The rings are hollow so the
  horizon stays visible inside them. The box and grid are hidden and the photo doesn't move while the line is adjusted.
- Drag a ring to move that end; the other end stays, so the line rotates. Drag the line to move all of it. Rings can't leave the photo or
  come closer than 40 pt.
- A capsule at the bottom shows the instruction, the correction that will be applied, Cancel (Esc) and Level (Return).
- **Level** rotates the photo by the shown amount over 0.25 s (at once with Reduce Motion) and returns to crop mode to check the result.
  Return again finishes.
- A line steeper than 45° levels to vertical instead, so a building edge or lamp post works too. The capsule then reads "Drag the rings onto
  a vertical edge".
- It works on an already tilted photo: the correction is added to the current angle.
- The panel's ratio, swap, tilt and footer controls are disabled while the line is showing.

### 3.4 Keys in crop mode
Return, Esc, `R`, `H`, `X`, and ⌘Z / ⇧⌘Z for steps inside the session. `P`, `U` and `0`–`5` do nothing. This matters for `X`: outside the
mode it rejects the photo, so it must be handled before the culling keys in `LibraryKeys.handle`. `G` still switches tab. No key fires while
typing in a field; there, Return and Esc only end the typing.

### 3.5 Ways back
1. ⌘Z inside the mode steps back one drag, ratio, angle or Level.
2. Cancel drops the session.
3. After Done, ⌘Z and the History list treat the crop as one step ("Crop 3:2, −3.4°").
4. ↺ on the card removes the crop at any time, including after a relaunch.
5. Reset Settings / Reset All also removes it, and can itself be undone.

### 3.6 Where the crop shows
Darkroom canvas (Film, Split and Raw), histogram, Develop, export, grid and sidebar thumbnails, loupe (all three kinds), film strip, and the
frame locator in the 3D window. The window subtitle and the size in Info show the cropped size.

The microscope looks at the film, so its picture isn't rotated. Its reticle must land on the clicked detail: canvas positions are converted
through the crop in both directions, and the reticle is drawn rotated. If a new crop leaves the reticle outside, it moves to the crop's
centre. The 3D locator draws on the thumbnail, so it needs the same conversion.

## 4. Geometry

`Sources/FilmSimCore/FrameCrop.swift`. Pure, no UI.

```swift
public enum CropRatio: Codable, Sendable, Equatable { case original, free, fixed(Double, Double) }  // as displayed: width, height

public struct FrameCrop: Codable, Sendable, Equatable {
    public var quarterTurns: Int      // 0...3, clockwise
    public var angle: Double          // -45...45 degrees, clockwise
    public var rect: Rect?            // nil = largest box with the original ratio, centred
    public var ratio: CropRatio
    public struct Rect: Codable, Sendable, Equatable { public var centerX, centerY, width, height: Double }
}
```

- The centre is normalized 0…1 in the **unrotated source photo**, origin top left. Width and height are fractions of the source's **long edge
  `L`**, measured upright as displayed. So a 90° turn is only `quarterTurns ± 1` plus swapping width and height, and the values fit the proxy
  and the full-size image alike.
- `rect == nil` lets a photo that was only levelled return to exactly the full frame at 0°.
- Total rotation θ = 90° × quarterTurns + angle. With y pointing down, `R(θ) = [cos −sin; sin cos]` turns clockwise.
- Output position (u, v) in 0…1 to source pixels: `p = c + R(−θ) · ((u − ½)·w·L, (v − ½)·h·L)`. Everything uses this one mapping and its
  inverse. Use exact 0/±1 values for sin and cos when `angle == 0`.
- Half extents of the box in the source: `ex = (w|cos θ| + h|sin θ|)·L/2`, `ey = (w|sin θ| + h|cos θ|)·L/2`.
  It fits when `ex ≤ cx ≤ W − ex` and `ey ≤ cy ≤ H − ey`.
- Shrink to fit about the centre: `s = min(1, cx/ex, (W−cx)/ex, cy/ey, (H−cy)/ey)`.
- Moving: clamp the centre to those ranges in source axes. This is what makes it slide along the edge.
- Resizing: the anchor stays put. Fixed ratio: the largest t in 0…1 between the start box and the requested box that fits. Free: solve width
  first, then height, so the box slides. The conditions are linear in t.
- Level: φ is the line's angle, clockwise, brought into (−45°, 45°] by adding or subtracting 90°. New angle = angle − φ. If that leaves ±45°,
  move 90° into `quarterTurns` and keep the box's displayed width and height.
- Output pixels: `round(w·L) × round(h·L)`, at least 1, measured on the full-size image. Never upscaled. At `angle == 0` the origin snaps to
  whole pixels.
- `validate()`: finite numbers, angle in range, sides > 0, ratio limits from §3.2. An invalid crop is dropped with a warning; the rest of the
  edit is kept.
- A box that is out of range for the actual photo (float rounding, proxy one pixel off) is shrunk when used, not rejected.

## 5. Rendering and state

**Canvas.** Full-frame textures stay as they are. `DisplayBlit.metal` gets three uniforms (`uvOrigin`, `uvDx`, `uvDy`) that turn picture
position into texture position, applied after `imgUV` is computed. `imageSize` becomes the cropped size, so `ViewportLayout` keeps doing fit,
pan, zoom and split without changes. Identity values must give today's output. Keep the Swift and Metal structs in the same field order and
alignment. Below 100% the shader averages the area each screen pixel covers instead of taking one sample. In crop mode the same mapping is given the rotated photo's bounding box; positions that map outside the texture must draw the
background, so the shader needs that check after the mapping as well. The zoom percentage (`oneToOneZoom`) uses the cropped size of the full-resolution photo.
Applying a crop resets zoom to fit.

**Files and thumbnails.** One new compute pass, `FilmPipeline.cropped(_ texture:, crop:) -> MTLTexture`, in a new `Shaders/CropResample.metal`:
- `angle == 0`: exact pixel copy, including quarter turns. On export this copy runs on the CPU (`FilmPipeline.copied`), which halves the peak memory.
- Otherwise **Lanczos-3** in linear light. For per-pixel noise the calculated contrast kept, averaged over all positions, is 89%, against
  81% for Catmull-Rom and 67% for bilinear. Real grain spans several pixels and should lose less. Clamp results to ≥ 0 and sample positions
  to the photo's edge.
- Called just before encoding in `makeBatchThumbnail`, `makeUnprocessedImage`, both strip functions and `histogram`, and on export. No crop
  skips the pass.

**Export.** `DevelopedExportCache` keeps the full uncropped image, keyed as today. `exportImage` crops it just before `ImageExporter.export`.
Changing only the crop and exporting again must not develop again. `RenderOptions` doesn't get a crop field.

**View model.** `CatalogFrameEdit.crop: FrameCrop?` (nil = none; a no-op crop is stored as nil). `DarkroomViewModel` has a `crop` property that
joins `currentFrameEdit()`, `applyFrameEdit` and `defaultFrameEdit` (nil). Undo of a crop only moves uniforms, but must still refresh
histogram, strip and thumbnail. After Done, a full-resolution develop stays on screen: `onParameterChanged` sets `showingFullRes = false`, so
the crop needs its own path.
- `pasted(onto:)` and `pastedWithoutExposureAndWB(onto:)` keep the target's crop. `applyingRecipe` already does, since it copies `self`; test it.
- `HistoryLabel`: the ratio name and angle, or "Crop Off". When other settings changed too, crop counts as one change.
- `stripRenderedFor` must include the crop, or strip thumbnails go stale.
- `previewKey` hashes the encoded edit. With `crop == nil` nothing may be encoded, so existing thumbnails stay valid.

**Session.** `Sources/Latent/CropSession.swift`, `@MainActor @Observable`: draft, `base` box, undo and redo arrays, horizon line, and what to
restore on exit. Not in `DarkroomViewModel`, which is already 2,756 lines. One `endCropSession(apply:)` is called from every place in §3.2
"Finishing". Quitting calls it in `saveCatalogNow`.

**Overlay.** `Sources/Latent/Views/CropOverlay.swift`: an `NSView` above the canvas with `CAShapeLayer`s and its own mouse handling, using the
canvas's insets. `MetalCanvasNSView` gets no crop gestures. `Views/CropPanel.swift` holds the inspector panel, `InspectorSection.crop` the card.

**Catalog.** `currentSchemaVersion` 2 → 3, same file. An older schema 2 build would otherwise open the file and silently drop crops when
saving; with 3 it opens read-only with its existing warning. Schema 1 and 2 files load unchanged.

## 6. Phases

Each phase leaves a working app with `swift test` green (113 tests before this work).

| Phase | Contents | Check |
|---|---|---|
| **C0 Geometry** | `FrameCrop`, catalog field, schema 3, paste, history label | Unit tests in §7 |
| **C1 Rendering** | Shader mapping, resample pass, every place in §3.6 | A crop put into a throwaway catalog by hand shows correctly everywhere; without a crop, output is unchanged |
| **C2 Crop mode** | Card, panel, overlay, session, keys, ratios, 90° turns, tilt | Every row of §3.2–3.5 tried in the app |
| **C3 Horizon** | Line tool, Level, vertical | A sample with a known tilt levels to within 0.1° |
| **C4 Finish** | VoiceOver labels and values, contrast over bright photos, README line, screenshots, this file's outcome section | |

## 7. Tests

- **Geometry:** mapping there and back for all turns and random angles; no crop = identity; random boxes always end inside the photo; tilt
  away and back restores the box; four 90° turns = start; Level for lines at ±3°, ±44°, ±46° and 90° and on an already tilted photo;
  portrait, landscape and square sources.
- **Pixels:** a test image with distinct corners, for all four turns, compared pixel by pixel; a 0° crop equals the same region of the
  uncropped render bit for bit; a constant image stays constant at 7.3° right to the edges.
- **Film scale:** grain and halation inside a crop are identical to the uncropped render of the same area.
- **Catalog:** schema 1 and 2 files load with edits intact; crop survives save and load; invalid crop dropped while the edit stays;
  `previewKey` of an uncropped edit unchanged (fixed expected value recorded before the change).
- **Speed, release build, 42 MP:** dragging and tilting at 60 fps; angled export crop measured and written into the outcome section;
  re-export after a crop change doesn't develop again.

## 8. Rules for the implementing agent

- Read `HANDOFF.md` first and use the `andrej-karpathy-skills:karpathy-guidelines` skill.
- **Never commit or push.** Leave changes in the working tree. Don't touch `/Applications` or the real catalog: use `LATENT_CATALOG_DIR` and
  `scripts/ui-snapshot.sh`.
- Command Line Tools only: no `@State`, no Xcode. UI state lives on `@Observable` models.
- Match the existing glass, amber-on-state and section-card style. Amber means active or primary.
- Stop and report if a decision in §2 turns out not to work. Don't quietly change it.
- Report test results as they are, and list anything not tried by hand.

## 9. Known limits and not included

- **Tight crops look soft before Develop.** The live preview is 1,400 px on the long edge and thumbnails 640 px, so a crop to half the width
  shows 700 px and 320 px. Develop and export use full resolution. A sharper preview for tight crops can come later.
- Not included: perspective correction, flip / mirror, automatic horizon detection, copying a crop to other photos, crop in the Light Table,
  reading Lightroom crops, crop in recipes, `filmsim-cli` options.

## 10. Outcome

Implemented by a Sonnet agent in two stages (C0–C1, then C2–C4), reviewed and corrected by the orchestrator.

- **Code:** `FilmSimCore/{FrameCrop,CropEditor}.swift`, `Shaders/CropResample.metal`; `Latent/{CropSession,DarkroomViewModel+Crop}.swift`,
  `Latent/Views/{CropOverlay,CropPanel}.swift`. Tests: `FrameCropTests`, `CropPixelTests`, `CropEditorTests`.
- **Corrected in review:** typed custom ratios swapped their numbers after the first field; a portrait custom ratio was shown reversed after reopening or undo;
  Level across ±45° animated the long way round; the session measured on the rounded preview, which cost a pixel of output height.
- **Measured (release build):** rotate drag 2.1 ms from event to drawn frame on average, 2.9 ms at most; angled 42 MP TIFF16 export from a finished develop 1.28 s,
  uncropped 0.57 s; the crop pass itself 31–42 ms. Exporting again after only a crop change doesn't develop again. Since `af0aa12` an untilted export is copied on the CPU with half the peak memory; a tilted one still
  peaks at about 2.5 GB for 42 MP.
- **Differs from the draft:** `R` isn't shown as a menu shortcut (the key monitor handles it, so it stays out of text fields); the panel note says that grain and halation don't
  change with the crop; the horizon line doesn't follow the photo if the window is resized while it is showing.
- **Not tried by hand:** VoiceOver, cursors, the look over a very bright photo, dragging the horizon line as a whole (unit-tested), Export and paste started mid-crop, and
  the zoom percentage on a cropped photo.
