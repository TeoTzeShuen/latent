# Catalog — Phase 3 Spec: settings commands, Locate…, thumbnails

Status: approved for implementation (2026-12-20). Builds on Phase 1 (`bc39e52`, `docs/specs/catalog-phase1.md`) and
Phase 2 (`6907e5d`, `docs/specs/catalog-phase2.md`), both implemented and hand-tested.

Implemented in two parts, in this order:
- **Part A** (sections 2–4): Copy / Paste / Reset Settings, Locate… for offline frames.
- **Part B** (sections 5–7): Light Table thumbnails.

Out of scope: multi-select on the Light Table, batch develop/export, named snapshots, generating thumbnails for frames that
have never been opened, automatic relinking of *other* frames by filename.

## 1. What exists (relevant parts)

- `Sources/FilmSimCore/Catalog.swift`: `CatalogFrameEdit { settings: DarkroomRecipe, decodeMode, highlightMode }`,
  `CatalogFileRef { path, bookmark; init(url:); resolve() }`, `CatalogFrame { …, edit, history }`, `CatalogStore`
  (`directory`, `catalogURL`, `backupURL`, `load()`, `save(_:)`).
- `Sources/FilmSimCore/EditHistory.swift`: `EditHistory` (`record(_:label:)`, `undo`, `redo`, `jump(to:)`, `current`),
  `HistoryLabel.describe`.
- `Sources/Latent/DarkroomViewModel.swift`:
  - `RollFrame { id, name (let), sourceURL, bracketURLs, …, fileRef, bracketRefs, edit, history, isOffline; resolveFileRefs() }`.
  - Catalog: `restoreCatalog`, `scheduleCatalogSave` (1 s debounce), `saveCatalogNow` (commits pending history first),
    `catalogStore`.
  - Edits: `currentFrameEdit()`, `defaultFrameEdit()` (seed 42), `applyFrameEdit(_:)` (assigns live params, no render, no
    capture, coerces missing add-ons), `captureActiveFrameEdit(label:)` (writes live edit into the active frame; with a
    label it commits pending history and records an explicit step immediately; it creates the history baseline lazily:
    "Import" = defaults if `edit == nil`, else "Previous Edits"), `commitPendingHistory()`,
    `restoreHistoryEdit(_:notice:)` (undo path: apply + reload-if-decode-changed or render under `suppressEditCapture`).
  - Frames: `importFiles`, `mergeBracketFiles`, `selectFrame`, `removeFrame`, `runFrameLoadLoop`,
    `reloadActiveFrameForDecodeChange`, `runProxyRenderLoop`, `developFullResolution`, `supportedRawExtensions`.
  - `RenderWorker` actor (top of file) owns `proxySession` / `fullSession` (`FilmRenderSession`) and `context` (`MetalContext`);
    its methods guard `activeFrameID == frameID`.
- `Sources/Latent/DarkroomViews.swift`: `LightTableSidebar` frame rows (icon, name, size, CRYSTAL / OFFLINE badges,
  `.contextMenu { Remove from Light Table }`).
- `Sources/Latent/LatentApp.swift`: `.commands` with `CommandMenu("Darkroom")` and the Phase 2 undo/redo group. Used
  shortcuts: ⌘O ⇧⌘M ⇧⌘T ⇧⌘I ⌥⌘S ⌘D ⇧⌘E ⌘Z ⇧⌘Z M \ ⇧\ ⌘0 ⌘1 ⌘2.

---

# Part A

## 2. Core helpers (add to `Sources/FilmSimCore/Catalog.swift`)

```swift
extension CatalogFrameEdit {
    /// Settings to paste onto a frame: everything from `self` except the grain seed, which stays the target's
    /// (`target?.settings.seed ?? defaultSeed`) so a pasted roll doesn't share one fixed grain pattern.
    public func pasted(onto target: CatalogFrameEdit?, defaultSeed: UInt32 = 42) -> CatalogFrameEdit
}

extension CatalogFileRef {
    /// Relinks an HDR bracket set after the user located its first file at `chosen`.
    /// Element 0 is `chosen`. Every other ref maps to `chosen`'s directory + that ref's last path component
    /// if a file exists there, else nil (still missing).
    public static func relinkBrackets(_ refs: [CatalogFileRef], chosen: URL) -> [URL?]
}
```

### Tests (append to `Tests/FilmSimCoreTests/CatalogTests.swift`)

1. `pasted(onto:)`: source seed 7, target seed 99 → result has every source field but seed 99; target nil → seed 42;
   decodeMode/highlightMode come from the source.
2. `relinkBrackets`: temp dir A with `b1.dng`, `b2.dng`, `b3.dng` refs; move `b1` and `b2` to temp dir B (not `b3`);
   `relinkBrackets(refs, chosen: B/b1.dng)` → `[B/b1, B/b2, nil]`.

## 3. App: Copy / Paste / Reset Settings

### 3.1 Model (`DarkroomViewModel.swift`)

- State: `var copiedEdit: CatalogFrameEdit?`, `var copiedFromName: String?` (read by menus).
- `func copySettings(from frameID: UUID? = nil)`: `frameID ?? activeFrameID`. For the active frame use the **live**
  `currentFrameEdit()` (after `commitPendingHistory()`); for another frame use its `edit ?? defaultFrameEdit()`.
  `statusNotice = "Copied settings from <name>."`
- `func pasteSettings(to frameID: UUID? = nil)`: no-op without `copiedEdit`. Target edit =
  `copiedEdit.pasted(onto: target.edit ?? (active ? currentFrameEdit() : nil))`. Apply with label `"Paste Settings"` via 3.2.
  `statusNotice = "Pasted settings onto <name>."`
- `func resetSettings(for frameID: UUID? = nil)`: target edit = `defaultFrameEdit()` (seed 42 included — a full reset).
  Apply with label `"Reset Settings"` via 3.2. `statusNotice = "Reset <name> to default settings."`
- `var canPasteSettings: Bool` (`copiedEdit != nil && activeFrameID != nil`).

### 3.2 `private func applyEditAsStep(_ edit: CatalogFrameEdit, to frameID: UUID, label: String)`

- **Active frame:** `commitPendingHistory()`; `cancelDevelop()`; remember old `decodeMode`/`highlightMode`;
  `applyFrameEdit(edit)`; `captureActiveFrameEdit(label: label)` (records one explicit step from the live — possibly
  add-on-coerced — values); then if decode/highlight mode changed and the frame has a source and isn't offline →
  `reloadActiveFrameForDecodeChange(id)`, else render with `onParameterChanged()` wrapped in `suppressEditCapture`
  (so no second step is captured). If `applyFrameEdit` set a missing-add-on notice, keep it instead of the success notice.
- **Inactive frame:** `commitPendingHistory()`; ensure `frames[i].history` exists using the Phase 2 baseline rule
  (`edit == nil` → `EditHistory(baseline: defaultFrameEdit(), label: "Import")`, else `"Previous Edits"` with the stored
  edit) — factor that rule into a small private helper used by both this and `captureActiveFrameEdit`, don't duplicate it;
  `frames[i].edit = edit`; `history.record(edit, label:)`; `scheduleCatalogSave()`. No render.
- Recording an edit equal to the current one is a no-op (EditHistory handles it); still show the notice.

### 3.3 Menus (`LatentApp.swift`, inside `CommandMenu("Darkroom")`, grouped with a `Divider()`)

- `Copy Settings` ⇧⌘C — disabled when no active frame.
- `Paste Settings` ⇧⌘V — disabled unless `canPasteSettings`. Title may include the source: `"Paste Settings from <name>"`.
- `Reset Settings` ⇧⌘R — disabled when no active frame.

### 3.4 Light Table row context menu (`DarkroomViews.swift`)

Order: `Copy Settings`, `Paste Settings` (disabled when `copiedEdit == nil`), `Reset Settings`, `Divider()`,
`Locate…` (only when `frame.isOffline`), `Remove from Light Table`. Each acts on **that row's** frame (pass `frame.id`).

## 4. App: Locate… for offline frames

- `RollFrame.name` becomes `var`.
- `func locateFrame(_ frameID: UUID)`:
  - `NSOpenPanel` (single file, `allowedContentTypes` from `supportedRawExtensions` like `presentOpenPanel`), title
    `"Locate <name>"`, `directoryURL` = nearest existing ancestor folder of the stored path (walk up until it exists).
  - If the chosen file is already another frame's `sourceURL` (standardized path compare): `errorMessage =
    "<file> is already on the Light Table."`, no change.
  - Single-file frame: `fileRef = CatalogFileRef(url: chosen)`; `name = chosen.lastPathComponent`.
  - Bracket frame: `CatalogFileRef.relinkBrackets(bracketRefs, chosen:)`; set `fileRef`, and each found element's
    `CatalogFileRef(url:)`; missing ones keep their old ref; name unchanged. If any are still missing set
    `errorMessage = "Still missing: <comma-separated file names>"`.
  - Then `resolveFileRefs()` (updates `sourceURL`, `bracketURLs`, `isOffline`), `scheduleCatalogSave()`; if it is no longer
    offline and is the active frame (or no frame is loading), `selectFrame(frameID)` to load it.
- Never move, copy or modify the photo files — only the stored reference changes.

---

# Part B

## 5. Core: thumbnail encoding — new file `Sources/FilmSimCore/PreviewThumbnail.swift`

```swift
public enum PreviewThumbnail {
    public static let defaultMaxLongEdge = 256
    /// Downscales a display texture (linear values in `linearColorSpace`, e.g. `.rgba16Float`, any storage mode) to fit
    /// `maxLongEdge` (aspect preserved, never upscaled) and encodes a Display P3 JPEG (quality 0.8).
    public static func jpegData(
        from texture: MTLTexture,
        linearColorSpace: CGColorSpace,
        maxLongEdge: Int = defaultMaxLongEdge,
        context: CIContext
    ) throws -> Data
}
```

- Implementation: `CIImage(mtlTexture:options: [.colorSpace: linearColorSpace])`, fix orientation so **row 0 of the texture
  is the top of the JPEG** (CIImage treats Metal textures as bottom-left origin — verify with the test, flip if needed),
  `CILanczosScaleTransform` or `transformed(by:)` to the target size, `context.jpegRepresentation(of:colorSpace:options:)`
  with `CGColorSpace(name: CGColorSpace.displayP3)` and `kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8`.
- Throw a small error enum when CI returns nil.
- Callers create the `CIContext` once (`CIContext(mtlDevice:)`) and reuse it.

`CatalogStore` additions (`Catalog.swift`):

```swift
public var previewsDirectory: URL                         // directory/Previews
public func previewURL(for frameID: UUID) -> URL          // Previews/<uuid>.jpg
public func savePreview(_ data: Data, for frameID: UUID) throws   // creates dir, atomic write
public func removePreview(for frameID: UUID)              // ignore missing
/// Deletes `*.jpg` files in Previews/ whose name isn't a kept UUID. Touches nothing else.
public func prunePreviews(keeping frameIDs: Set<UUID>)
```

## 6. Tests — new file `Tests/FilmSimCoreTests/PreviewThumbnailTests.swift`

1. Orientation + size: a 400×200 `LinearImage` whose top half is bright (≈0.8) and bottom half dark (≈0.02) →
   `FilmRenderSession(pipeline:image:)` → `jpegData(from: session.beforeDisplayTexture, linearColorSpace:
   image.colorSpace.linearCGColorSpace, maxLongEdge: 100, context: CIContext(mtlDevice:))` → decode with ImageIO →
   100×50, and mean luminance of the top rows > bottom rows by a clear margin. Look at existing tests for how they build a
   `FilmPipeline`/`MetalContext` and `LinearImage`.
2. No upscaling: 64×32 image with `maxLongEdge: 256` → 64×32.
3. `CatalogStore` previews: `savePreview` creates `Previews/<id>.jpg`; `removePreview` deletes it; `prunePreviews(keeping:)`
   deletes an orphan `<uuid>.jpg`, keeps the kept one, and leaves a non-jpg file and a non-UUID-named file alone.

## 7. App: thumbnails

### 7.1 Worker (`RenderWorker` in `DarkroomViewModel.swift`)

- Lazily create and keep one `CIContext(mtlDevice: context.device)` (check `MetalContext` for the device property name).
- `func makeThumbnail(frameID: UUID, texture: SendableTexture, maxLongEdge: Int) throws -> Data?` — `nil` unless
  `activeFrameID == frameID` and a session exists; uses `proxySession.colorSpace.linearCGColorSpace` (full and proxy
  sessions share the colour space).

### 7.2 Model

- `var thumbnails: [UUID: NSImage] = [:]` (observable; NSImage is fine on the main actor).
- `restoreCatalog`: for each restored frame, if `catalogStore.previewURL(for:)` exists, `thumbnails[id] = NSImage(contentsOf:)`;
  then `catalogStore.prunePreviews(keeping: Set(restored frame IDs))`.
- `private func scheduleThumbnailUpdate()`: 1 s debounce (cancel/restart a stored `Task`), then if the same frame is still
  active, not loading, has a `sourceURL` (skip the HDR chart) and `displayedAfterTexture != nil`:
  `await worker.makeThumbnail(...)` → `catalogStore.savePreview` → `thumbnails[id] = NSImage(data:)`. Errors are silent
  (log nothing to the user; thumbnails are a cache).
- Call it after: a successful frame load in `runFrameLoadLoop`, each completed proxy render in `runProxyRenderLoop`, and a
  completed full-res develop.
- `removeFrame`: `catalogStore.removePreview(for:)` and `thumbnails[id] = nil`.
- Pasting/resetting an inactive frame leaves its old thumbnail until it is next opened (acceptable).

### 7.3 Sidebar row (`DarkroomViews.swift`)

- When `model.thumbnails[frame.id]` exists, show it in place of the SF Symbol: `Image(nsImage:)` resizable,
  `.aspectRatio(contentMode: .fill)`, `.frame(width: 44, height: 32)`, `.clipped()`, corner radius 3, 50% opacity when
  offline. Otherwise keep the current SF Symbol (same frame width so rows align).
- No `@State`.

---

## 8. Constraints (both parts)

- Swift 6 strict concurrency; `DarkroomViewModel` is `@MainActor @Observable`; no `@State` or other SwiftUI property-wrapper
  macros beyond existing patterns (CommandLineTools-only builds lack SwiftUIMacros).
- Surgical changes; keep Phase 1 and 2 behaviour intact (per-frame edits, defaults on import, offline handling, history,
  undo/redo, save on quit). No reformatting.
- No new dependencies or targets (CoreImage, ImageIO, Metal are already linked in FilmSimCore; AppKit in Latent).
- Don't touch shaders, the film pipeline, Microscope3D*, README/METHODOLOGY/HANDOFF/TODO, or the specs.
- Never write, move or delete photo files. The only files deleted are `Previews/*.jpg` inside the catalog directory.
- Do not commit.

## 9. Acceptance

- `swift build`, `swift build -c release` clean of new warnings in touched files; full `swift test` green.
- Manual (orchestrator/user):
  - A: ⇧⌘C on frame 1, select frame 2, ⇧⌘V → frame 2 matches frame 1's look but keeps its grain seed; one "Paste Settings"
    step, ⌘Z reverts. Context-menu Paste on an inactive frame → its History shows the step when opened. ⇧⌘R → defaults,
    one "Reset Settings" step. Move a RAW to another folder (same volume names don't matter) so it goes OFFLINE → Locate…
    → loads, survives relaunch.
  - B: open a frame → thumbnail appears in the sidebar within ~1–2 s, updates after a slider change, survives relaunch, is
    right side up with correct colours; remove the frame → its `Previews/<id>.jpg` is deleted.
