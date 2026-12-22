# Catalog — Phase 1 Spec: persistent Light Table + per-frame edits

Status: implemented 2026-12-20 (`bc39e52`). The catalog file has since changed: `light-table-grid.md` §8.
Scope: Phase 1 only. History/undo (Phase 2) and thumbnails/relink/copy-paste settings (Phase 3) are **out of scope** — do not build them.

## 1. Goal

Today the Light Table (`DarkroomViewModel.frames`) lives only in memory, and all darkroom
parameters are single global properties on `DarkroomViewModel`, shared by every frame.

After Phase 1:

1. Frames the user imported are still on the Light Table after quitting and relaunching Latent,
   and the previously active frame is re-selected.
2. Each frame has its **own** edit settings (stock, readout, exposure, WB, halation, grain, seed, decode
   mode, …). Switching frames swaps the settings in the Inspector to that frame's settings.
3. Newly imported frames start from **defaults** (not the currently-shown settings).
4. A frame can be removed from the Light Table (catalog only — never touches the file on disk).
5. A frame whose file has gone missing shows as **offline** instead of disappearing.

Like Lightroom's `.lrcat`: the catalog stores references + edit settings, never pixels.
Because grain is hash-seeded and the seed is part of the edit, re-developing reproduces
the image exactly — **do not persist developed images or `isDeveloped`.**

## 2. Storage

- Directory: `~/Library/Application Support/Latent/Catalog/` (per-machine, not synced).
  Override with env var `LATENT_CATALOG_DIR` (same pattern as `LATENT_ADDONS_DIR` in `AddonLibrary`).
- Files:
  Since schema 2 they are `catalog-v2.json` and `catalog-v2.bak.json`; the old `catalog.json` is only read. `catalog.json` below means the current file.
  - `catalog.json` — the catalog.
  - `catalog.bak.json` — copy of the last good `catalog.json`, refreshed once per launch after a successful load.
  - `catalog.corrupt-<yyyyMMdd-HHmmss>.json` — a catalog that failed to decode, moved aside (never deleted, never overwritten).
- Encoding: `JSONEncoder` with `[.prettyPrinted, .sortedKeys]`, `dateEncodingStrategy = .iso8601`; matching decoder.
- Writes are atomic (`Data.write(to:options: .atomic)`), creating the directory if needed.
- One running copy of Latent at a time writes (since 2026-12-22): it holds a `flock` on the folder, which ends with the process. Another
  copy on the same Mac opens the catalog read-only and says so. Nothing guards against two Macs that share the folder.
- Thumbnails of photos that aren't in the catalog are deleted only after a complete load, and never while a `catalog.corrupt-*.json` is there.

## 3. Core model — new file `Sources/FilmSimCore/Catalog.swift`

All types `public`, `Codable`, `Sendable`, `Equatable`. Reuse existing types; do not duplicate parameter lists.

```swift
/// Per-frame edit state. `settings` reuses DarkroomRecipe (validation + forward-compatible optional fields).
public struct CatalogFrameEdit: Codable, Sendable, Equatable {
    public var settings: DarkroomRecipe      // id = "frame-edit", name = "Frame Edit"; seed ALWAYS non-nil
    public var decodeMode: RawDecodeMode     // default .cameraWB
    public var highlightMode: RawHighlightMode // default .clip
}

public struct CatalogFileRef: Codable, Sendable, Equatable {
    public var path: String          // absolute POSIX path at last successful resolution
    public var bookmark: Data?       // URL.bookmarkData(); nil if creation failed
    public init(url: URL)            // fills path + best-effort bookmark (try?)
    /// Resolve: bookmark first (options [.withoutUI, .withoutMounting]); if it resolves to an existing file use it,
    /// else fall back to `path` if a file exists there; else nil (offline).
    /// Returns the URL plus `refreshed: CatalogFileRef?` — non-nil when the bookmark was stale or the
    /// resolved path differs from `path` (caller should store it).
    public func resolve() -> (url: URL, refreshed: CatalogFileRef?)?
}

public struct CatalogFrame: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var file: CatalogFileRef
    public var brackets: [CatalogFileRef]?   // HDR bracket merges (first element == file)
    public var addedAt: Date
    public var fullWidth: Int                // 0 until first load
    public var fullHeight: Int
    public var edit: CatalogFrameEdit?       // nil = never edited → defaults
}

public struct LatentCatalog: Codable, Sendable, Equatable {
    public var schemaVersion: Int            // 1
    public var activeFrameID: UUID?
    public var frames: [CatalogFrame]
    public static let currentSchemaVersion = 1
    public static let empty: LatentCatalog
}

public struct CatalogLoadResult: Sendable {
    public var catalog: LatentCatalog
    public var warning: String?              // human-readable, shown in the UI's errorMessage/statusNotice
}

public struct CatalogStore: Sendable {
    public let directory: URL
    public init(directory: URL)
    public static func defaultDirectory() -> URL   // honours LATENT_CATALOG_DIR
    public var catalogURL: URL                     // directory/catalog.json
    public var backupURL: URL                      // directory/catalog.bak.json
    public func load() -> CatalogLoadResult
    public func save(_ catalog: LatentCatalog) throws
}
```

### `load()` behaviour

| State | Result |
|---|---|
| No `catalog.json`, `.bak` decodes | the backup's catalog; warning says the file was missing and was restored from backup. |
| Neither exists (fresh install) | the old schema 1 catalog if there is one, else `.empty`; `warning == nil`. Do **not** create files. |
| Written by a newer Latent | what can be read, read-only: nothing is saved. Warning says so. |
| `catalog.json` decodes | that catalog; then copy it to `catalog.bak.json` (replace). `warning == nil`. |
| `catalog.json` fails to decode, `.bak` decodes | move bad file to `catalog.corrupt-<ts>.json`; return the backup's catalog; warning says the catalog was restored from backup and names the moved-aside file. |
| Both fail / no `.bak` | move bad file aside as above; return the old schema 1 catalog if there is one, else `.empty`; warning names the moved-aside file. |

- Moving the bad file aside means the next `save` can never overwrite the user's only copy.
- Frames whose `edit.settings.validate()` throws: set that frame's `edit = nil` and mention it in the warning. Do not drop the frame.
- Unknown JSON keys are ignored (default `Codable` behaviour) — no special handling needed.

## 4. Tests — add to `Tests/FilmSimCoreTests/` (new file `CatalogTests.swift`, swift-testing `@Test`/`#expect`, temp dirs under `FileManager.default.temporaryDirectory`, cleaned with `defer`)

1. Round-trip: catalog with 3 frames (one with `edit == nil`, one with `.print(paperID:)` readout + non-default fields, one bracket frame) → `save` → `load` → `==`.
2. Fresh directory (doesn't exist) → `load()` returns empty, no warning, directory/file not created.
3. `save` into a non-existent directory creates it; only `catalog.json` exists afterwards (no temp leftovers).
4. Successful `load` writes `catalog.bak.json` identical in content to `catalog.json`.
5. Corrupt `catalog.json` + valid `.bak` → returns backup contents, warning non-nil, `catalog.json` gone, exactly one `catalog.corrupt-*.json` exists with the original bytes.
6. Corrupt `catalog.json`, no `.bak` → empty, warning non-nil, corrupt bytes preserved in moved-aside file.
7. Minimal hand-written JSON (frame with no `edit`, no `brackets`, no `bookmark`) decodes.
8. Frame with an invalid edit (e.g. `scanContrast: 0`) → frame kept, `edit == nil`, warning non-nil.
9. `CatalogFileRef`: (a) create file, ref, rename the file within the same temp dir → `resolve()` returns the new path and `refreshed != nil`; (b) delete the file → `resolve() == nil`; (c) `bookmark = nil`, file at `path` → resolves to `path`.

`swift test` must pass in full (currently 50/50 + the new tests).

## 5. App wiring — `Sources/Latent/`

### 5.1 `RollFrame` (in `DarkroomViewModel.swift`)

Add the fields needed to round-trip to `CatalogFrame`: `addedAt: Date`, `fileRef: CatalogFileRef?`,
`bracketRefs: [CatalogFileRef]?`, `edit: CatalogFrameEdit?`, `isOffline: Bool = false`.
`sourceURL == nil` (the HDR test chart) is **never persisted**.

### 5.2 Edit capture / apply (refactor, don't duplicate)

- Extract from `applyRecipe(_:)` the block that assigns every parameter (between `suppressParameterRender = true` and `= false`) into `private func assignParameters(from recipe: DarkroomRecipe)`. `applyRecipe` keeps its add-on checks, then calls it. Behaviour of `applyRecipe` must be unchanged.
- Extract from `presentSaveRecipePanel()` the `DarkroomRecipe(...)` construction into `private func captureRecipe(id: String, name: String, author: String?) -> DarkroomRecipe`. `presentSaveRecipePanel` uses it; behaviour unchanged.
- `func currentFrameEdit() -> CatalogFrameEdit` — `captureRecipe(id: "frame-edit", name: "Frame Edit", author: nil)` with `seed` always set, plus `decodeMode`, `highlightMode`.
- `static/func defaultFrameEdit() -> CatalogFrameEdit` — stock = `liminal_640t` if installed else first stock (same rule as `init`), `DarkroomRecipe` initializer defaults otherwise, `seed: 42`, `.cameraWB`, `.reconstruct` (`.clip` until 2026-12-21).
  Applying `defaultFrameEdit()` must reproduce exactly the parameter values a fresh launch has today (check the property initial values at `DarkroomViewModel.swift` ~343–413: e.g. `halationModel .fresnelFFT`, `scannerProfile .statusM`, `useAutoShutter true`, `useNativeWB true` with `manualKelvin = stock.balancedKelvin`).
- `private func applyFrameEdit(_ edit: CatalogFrameEdit)`:
  - Sets `isApplyingFrameEdit = true` (new private flag) for the duration.
  - Sets `decodeMode` / `highlightMode` **without** triggering their `didSet` reload (guard the `didSet` bodies with `!isApplyingFrameEdit`). The subsequent frame load in `selectFrame` already reads `decodeMode`/`highlightMode`.
  - Calls `assignParameters(from: edit.settings)` with `suppressParameterRender = true`.
  - If the edit's stock / print paper / LUT is not installed: apply the same fallback coercion `reloadAddons` does (extract that coercion into `private func coerceMissingAddons() -> Bool` and reuse it in both places), and set `statusNotice` to e.g. "Frame uses stock 'x', which is not installed — showing \<fallback>. Saved settings are kept until you edit this frame." **The frame's stored `edit` is not modified by this.**
  - Does not call `onParameterChanged()` (the frame load renders with the new options).

### 5.3 When the active frame's edit is written

`private func captureActiveFrameEdit()` — writes `currentFrameEdit()` into `frames[activeIdx].edit` (skip if no active frame) and calls `scheduleCatalogSave()`.

Call it:
- In `onParameterChanged()` **after** the `suppressParameterRender` guard, unless `suppressEditCapture` is true.
- In the `decodeMode` / `highlightMode` `didSet` when a real user change happens (i.e. not while `isApplyingFrameEdit`).

`reloadAddons(triggerRender: true)` must not capture (its fallback coercion is not a user edit): wrap its `onParameterChanged()` call with a new private `suppressEditCapture = true/false`. If after a reload the active frame's stored edit's add-ons are now all installed (user just imported the missing stock), re-apply the stored edit via `applyFrameEdit` and render.

User-driven paths that must capture (they already end in `onParameterChanged()` — just verify): slider/picker changes, `applyRecipe`, `applyRawAmbientWB`, `randomizeSeed`, `importAddons` selecting a newly imported stock/readout.

### 5.4 Frame selection

`selectFrame(_:)`: the outgoing frame's edit is already current (captured on every change), so just apply the incoming frame's `edit ?? defaultFrameEdit()` via `applyFrameEdit` **before** the load loop starts (before `pendingLoadFrameID`/`runFrameLoadLoop`). Then set `activeFrameID`, persist (`scheduleCatalogSave()`). Note that `decodeMode`'s `didSet` currently reloads `activeFrameID` — the `isApplyingFrameEdit` guard prevents a spurious reload of the outgoing frame.

The HDR test chart frame also gets its own in-memory edit (same mechanism) but is not persisted.

### 5.5 Import

- `importFiles` / `mergeBracketFiles`: new frames get `addedAt = Date()`, `fileRef = CatalogFileRef(url:)` (and `bracketRefs` for brackets), `edit = nil` → defaults on first select. Re-importing a file already on the table selects the existing frame and keeps its edit (existing dedupe logic). Call `scheduleCatalogSave()`.
- After a successful load in `runFrameLoadLoop`, `fullWidth/fullHeight` are updated — `scheduleCatalogSave()` there too.

### 5.6 Remove from Light Table

- `func removeFrame(_ frameID: UUID)`: remove from `frames`; if it was active, `cancelDevelop()` and select the next frame (same index, else previous), or `loadSyntheticChart()` if none left. `scheduleCatalogSave()`. **Never touches the file on disk.**
- Sidebar (`LightTableSidebar` in `DarkroomViews.swift`): `.contextMenu { Button("Remove from Light Table") { model.removeFrame(frame.id) } }` on each frame row. No confirmation dialog (non-destructive).

### 5.7 Offline frames

- At restore, resolve each frame's `fileRef` (and every bracket ref). Unresolvable → `isOffline = true`. Refreshed refs replace the stored ones (then save).
- Sidebar row: when `isOffline`, show a small "OFFLINE" badge styled like the existing "CRYSTAL" badge but `.secondary`/red-ish, and dim the name.
- Selecting an offline frame: don't start a load; set `errorMessage = "File not found: <path>"` and keep the previous image cleared/unchanged — pick whichever is simpler and doesn't crash. Still apply its edit so the Inspector shows its settings.
- Re-check on select: if the file has reappeared, clear `isOffline` and load normally.

### 5.8 Launch / save / quit

- `init`: after `reloadAddons`, create `CatalogStore(directory: CatalogStore.defaultDirectory())`, `load()`, convert frames to `RollFrame`s (resolving refs as in 5.7), keep `catalog.activeFrameID` as the frame to restore. Show `warning` via `errorMessage` if non-nil.
- `bootstrapEngine`: once the worker is ready — process `pendingLaunchURLs` as today (Finder "Open With" imports win selection); otherwise if restored frames exist select the restored active frame (fall back to first non-offline frame); otherwise `loadSyntheticChart()` as today.
- `scheduleCatalogSave()`: debounce ~1 s (cancel the previous pending `Task`, `try await Task.sleep`, then `saveCatalogNow()`).
- `saveCatalogNow()`: build `LatentCatalog` from `frames` (excluding `sourceURL == nil`) + `activeFrameID` (nil if the active frame is the chart), `try store.save(...)`; on failure set `errorMessage` ("Could not save catalog: …"). Synchronous on the main actor is fine.
- Quit: add `applicationWillTerminate(_:)` to `LatentAppDelegate` calling a new `onWillTerminate: (() -> Void)?` closure, wired in `LatentApp`'s `.onAppear` next to `onOpenURLs`, which calls `model.saveCatalogNow()`.

## 6. Constraints

- Swift 6 strict concurrency; `DarkroomViewModel` is `@MainActor @Observable`. **No `@State`** (CLT-only builds lack SwiftUIMacros) — keep state on the model.
- No new dependencies, no SQLite, no new targets.
- Surgical changes: don't reformat or refactor code beyond the extractions named above. Match existing style.
- Do not touch shaders, the render pipeline, `Microscope3D*`, README/METHODOLOGY/HANDOFF/TODO.
- The catalog must never write into, move, or delete any photo file or folder.
- Do not commit.

## 7. Acceptance

1. `swift build` (debug) and `swift build -c release` succeed with no new warnings in touched files.
2. `swift test` all green (existing + section 4).
3. Manual (done by the orchestrator/user): import 3 RAWs, give each a different stock + exposure, quit, relaunch → same 3 frames, each with its own settings, last active re-selected; rename one RAW in Finder → still loads; delete/move one off-volume → OFFLINE badge; remove a frame via context menu → gone after relaunch, file untouched.
