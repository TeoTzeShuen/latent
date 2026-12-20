# Catalog — Phase 2 Spec: per-frame edit history + undo/redo

Status: approved for implementation (2026-12-20). Builds on Phase 1 (`docs/specs/catalog-phase1.md`, implemented and hand-tested).
Out of scope (Phase 3): thumbnails, Locate…/relink, Copy/Paste Settings, Reset to Defaults, named snapshots. Do not build them.

## 1. Goal

Lightroom-style History for each frame:

1. Every deliberate change to a frame's settings becomes a **history step** with a readable label
   ("Exposure 1.50", "Film Stock portra_400", "Recipe: Night Walk").
2. A slider drag produces **one** step, not one per tick.
3. **⌘Z / ⇧⌘Z** undo/redo through the active frame's steps. Each frame has its own history.
4. A **History** list in the Inspector shows the steps; clicking one jumps to it.
5. History is saved in the catalog, so undo still works after quitting and relaunching.

## 2. Phase 1 recap (what exists)

- `Sources/FilmSimCore/Catalog.swift`: `CatalogFrameEdit { settings: DarkroomRecipe, decodeMode, highlightMode }`,
  `CatalogFrame { …, edit: CatalogFrameEdit? }`, `LatentCatalog`, `CatalogStore` (`load()` with backup/corrupt handling and a
  private `validated(_:warnings:)` that resets invalid edits), JSON `.prettyPrinted, .sortedKeys`, ISO-8601 dates.
- `Sources/Latent/DarkroomViewModel.swift`: `RollFrame.edit` is the live, always-current edit of each frame.
  `captureActiveFrameEdit()` writes `currentFrameEdit()` into `frames[active].edit` and calls `scheduleCatalogSave()`. It is
  called from `onParameterChanged()` (after the `suppressParameterRender` guard, unless `suppressEditCapture`) and from the
  `decodeMode`/`highlightMode` didSets (unless `isApplyingFrameEdit`). `applyFrameEdit(_:)` assigns a stored edit to the live
  parameters without rendering or capturing (and coerces missing add-ons). `selectFrame`, `removeFrame`, `saveCatalogNow`,
  `scheduleCatalogSave` (1 s debounce), `restoreCatalog`, `defaultFrameEdit()` exist.

## 3. Core — new file `Sources/FilmSimCore/EditHistory.swift`

Pure value types, no AppKit. `public`, `Codable`, `Sendable`, `Equatable`, with public inits.

```swift
public struct HistoryStep: Codable, Sendable, Equatable {
    public var label: String
    public var date: Date
    public var edit: CatalogFrameEdit
}

public struct EditHistory: Codable, Sendable, Equatable {
    public static let maxSteps = 100
    public private(set) var steps: [HistoryStep]   // never empty; steps[0] is the baseline
    public private(set) var cursor: Int            // index of the step matching the frame's current edit

    public init(baseline: CatalogFrameEdit, label: String, date: Date = Date())

    public var current: CatalogFrameEdit { get }   // steps[cursor].edit
    public var canUndo: Bool { get }               // cursor > 0
    public var canRedo: Bool { get }               // cursor < steps.count - 1
    public var undoLabel: String? { get }          // label of steps[cursor] when canUndo (the step undo would revert)
    public var redoLabel: String? { get }          // label of steps[cursor + 1] when canRedo

    /// Appends a step after the cursor. No-op (returns false) if `edit == current`.
    /// Discards any redo tail (steps after cursor) first. Enforces `maxSteps` by removing steps[1]
    /// (oldest non-baseline) — steps[0] is always kept — and keeps `cursor` pointing at the new last step.
    @discardableResult
    public mutating func record(_ edit: CatalogFrameEdit, label: String, date: Date = Date()) -> Bool

    public mutating func undo() -> CatalogFrameEdit?          // nil when !canUndo
    public mutating func redo() -> CatalogFrameEdit?          // nil when !canRedo
    public mutating func jump(to index: Int) -> CatalogFrameEdit?  // nil if out of range or == cursor

    /// True when steps is non-empty, cursor in range, and every step's settings.validate() passes.
    public var isValid: Bool { get }
}
```

Custom `Codable` is **not** needed; synthesized coding of `steps` + `cursor` is fine (`private(set)` still encodes/decodes).

### 3.1 Step labels — `public enum HistoryLabel` in the same file

```swift
public enum HistoryLabel {
    /// Human-readable label for the change from `old` to `new`.
    public static func describe(from old: CatalogFrameEdit, to new: CatalogFrameEdit) -> String
}
```

Rules:
- Encode `old.settings` and `new.settings` with `JSONEncoder` and turn them into `[String: Any]` via `JSONSerialization`.
  Compare per key, **ignoring** `schemaVersion`, `id`, `name`, `author`, `description`. A key present on one side only counts as
  changed (absent = optional left at default). Also compare `decodeMode` and `highlightMode`.
- Display names (match the Inspector's wording; adjust a name only if the Inspector clearly uses another one):
  `stockID` Film Stock · `readout` Readout · `gauge` Gauge · `exposureEV` Exposure · `whiteBalanceKelvin` White Balance ·
  `whiteBalanceDuv` Tint · `illuminantPreset` Illuminant · `opticalFilter` Lens Filter · `viewingKelvin` Viewing Light ·
  `scanContrast` Scan Contrast · `halationScale` Halation · `halationModel` Halation PSF · `chiefRayTilt` Chief-Ray Tilt ·
  `enableDIR` DIR Couplers · `developerExhaustion` Developer Exhaustion · `shutterSeconds` Reciprocity Shutter ·
  `pushPullStops` Push/Pull · `scannerProfile` Scanner · `lutInputSpace` LUT Input · `callierSpecularity` Callier ·
  `enlargerMtfSigmaMm` Enlarger MTF · `enlargerFlare` Enlarger Flare · `grainScale` Grain Scale · `microDirStrength` Micro-DIR ·
  `seed` Grain Seed · `decodeMode` RAW WB · `highlightMode` Highlights. Unknown keys: use the key itself.
- Value formatting for the new value: number with a fractional part → `String(format: "%.2f")`; integer-valued number → no
  decimals (`seed`, Kelvin); Bool → `On`/`Off`; string → as is; key absent in new → `Default`.
  Note: `JSONSerialization` yields `NSNumber`; distinguish Bool via `CFGetTypeID(n) == CFBooleanGetTypeID()`.
- Exactly one changed key → `"<Name> <value>"`, e.g. `Exposure 1.50`, `DIR Couplers Off`, `Film Stock portra_400`.
- Two or more → `"<first Name> + <n-1> more"`, ordered by the display-name list above.
- None → `"Edit"`.

### 3.2 Catalog changes (`Catalog.swift`)

- `CatalogFrame` gains `public var history: EditHistory?` (nil when absent → Phase 1 catalogs decode unchanged). Add it to the
  init with default `nil`.
- `CatalogStore.validated`: if a frame's `history` is present and `!isValid`, set it to nil and mention the frame in the warning
  ("History was reset for: …"). If `history` is valid but `history.current != frame.edit` and `edit != nil`, keep it — the app
  reconciles (5.5).

## 4. Tests — new file `Tests/FilmSimCoreTests/EditHistoryTests.swift` (swift-testing, same style as `CatalogTests.swift`)

1. `init` → 1 step, cursor 0, `!canUndo`, `!canRedo`, `current == baseline`.
2. `record` appends and moves cursor; recording an edit equal to `current` returns false and changes nothing.
3. `undo`/`redo` return the right edits; `undoLabel`/`redoLabel` correct; `undo()` at cursor 0 and `redo()` at the end return nil.
4. `record` after two undos drops the redo tail (count shrinks then grows by one; `!canRedo`).
5. Cap: baseline + 150 records → `steps.count == 100`, `steps[0]` is the baseline, last is the newest, cursor == 99, and undoing
   99 times reaches the baseline.
6. `jump(to:)`: valid index returns that edit and moves cursor; out-of-range and same-index return nil.
7. Codable round trip of `EditHistory`; a `LatentCatalog` with a frame carrying history round-trips via `CatalogStore`;
   Phase 1-format JSON (no `history` key) loads with `history == nil`.
8. `CatalogStore.load` with a frame whose history has `cursor` out of range → frame kept, `history == nil`, warning non-nil.
9. `HistoryLabel.describe`: exposure 0 → 1.5 gives `Exposure 1.50`; `enableDIR` true → false gives `DIR Couplers Off`;
   `seed` 42 → 7 gives `Grain Seed 7`; `decodeMode` `.cameraWB` → `.autoWB` gives `RAW WB auto`;
   `developerExhaustion` nil → 0.3 gives `Developer Exhaustion 0.30`; 0.3 → nil gives `Developer Exhaustion Default`;
   exposure + scanContrast changed gives `Exposure + 1 more`; identical edits give `Edit`.

Full `swift test` must pass (59 existing + these).

## 5. App wiring — `Sources/Latent/`

### 5.1 `RollFrame`

Add `var history: EditHistory? = nil`. Round-trip it in `restoreCatalog` / `saveCatalogNow`. The HDR chart gets in-memory
history too (never persisted, same as its edit).

### 5.2 Recording steps (coalescing)

`RollFrame.edit` stays the live, always-current edit (Phase 1 behaviour unchanged). History is recorded from it:

- New private state: `historyCommitTask: Task<Void, Never>?`, `historyPendingFrameID: UUID?`.
- `captureActiveFrameEdit(label: String? = nil)` (extend the existing function):
  - After updating `frames[idx].edit`, ensure `frames[idx].history` exists (see 5.5 for the baseline).
  - `label == nil` (sliders, pickers, toggles — the normal path): set `historyPendingFrameID = activeFrameID` and (re)start a
    **0.5 s** debounce task that calls `commitPendingHistory()`.
  - `label != nil` (explicit action): call `commitPendingHistory()` first (so an earlier unrelated drag becomes its own step),
    then record immediately with that label.
- `commitPendingHistory()`: cancel the task; if `historyPendingFrameID` refers to a frame that still exists and has an `edit`,
  `history.record(edit, label: HistoryLabel.describe(from: history.current, to: edit))`; clear the pending ID;
  `scheduleCatalogSave()` if a step was recorded. Safe to call when nothing is pending.
- Explicit labels: `applyRecipe` → `"Recipe: <recipe.name>"`; `applyRawAmbientWB` → `"As-Shot White Balance"`. Thread the label
  through so these record immediately (e.g. a private `pendingExplicitHistoryLabel` consumed by the next capture, or pass the
  label into the capture directly — whichever is the smaller change). Everything else uses generated labels.
- `commitPendingHistory()` must be called **before**: undo, redo, jump, `selectFrame` (for the outgoing frame — before
  `applyFrameEdit` of the incoming one), `removeFrame`, and at the start of `saveCatalogNow()` (so quit never loses the last
  step).
- Captures suppressed today (`suppressEditCapture`, `isApplyingFrameEdit`, `suppressParameterRender`) record no history.

### 5.3 Undo / redo / jump

```swift
var canUndo: Bool          // active frame's history?.canUndo, or true if a pending (uncommitted) change exists
var canRedo: Bool          // false while a change is pending
var undoMenuTitle: String  // "Undo <undoLabel>" or "Undo"; use the pending change's generated label if pending
var redoMenuTitle: String  // "Redo <redoLabel>" or "Redo"
func undo()
func redo()
func jumpToHistoryStep(_ index: Int)
```

Each: `commitPendingHistory()`, then move the active frame's history, then **restore** the resulting edit:

- `private func restoreHistoryEdit(_ edit: CatalogFrameEdit)`: note old `decodeMode`/`highlightMode`; set
  `frames[idx].edit = edit`; `applyFrameEdit(edit)`; then if decode or highlight mode changed and the frame isn't offline →
  `reloadActiveFrameForDecodeChange(id)`; otherwise render via `onParameterChanged()` wrapped in `suppressEditCapture`
  (undo must not record a new step). `scheduleCatalogSave()`. Set `statusNotice` to `"Undo: <label>"` / `"Redo: <label>"` /
  `"History: <label>"`. (`applyFrameEdit` sets its own missing-add-on notice; let that one win if it fires.)
- No-ops when there is no active frame or nothing to undo/redo. Must not crash while a frame is loading or developing
  (`cancelDevelop()` first, like `selectFrame`).

### 5.4 Menu shortcuts (`LatentApp.swift`)

Add `CommandGroup(replacing: .undoRedo)` with `Button(model.undoMenuTitle) { model.undo() }` `⌘Z`, `.disabled(!model.canUndo)`
and `Button(model.redoMenuTitle) { model.redo() }` `⇧⌘Z`, `.disabled(!model.canRedo)`. The Inspector has no text fields, so
taking over ⌘Z is fine. If the menu titles don't update live from the `@Observable` model, static "Undo"/"Redo" titles are
acceptable — say so in the report.

### 5.5 Baseline and reconciliation

- Brand-new frame (imported this session, `edit == nil`): on its first capture, create the history with baseline
  `defaultFrameEdit()` labelled `"Import"` **before** recording the change, so the first undo returns to defaults.
- Phase 1 frame with `edit != nil` and `history == nil` (restored from an old catalog): baseline = its stored `edit`, label
  `"Previous Edits"`.
- Restored frame whose `history.current != edit` (e.g. a crash between saves): record `edit` with label `"Recovered"` at
  restore time.
- History is created lazily (on first capture or restore), not for frames the user never touches.

### 5.6 History panel (`DarkroomViews.swift`)

- A new `historySection` in `InspectorSidebar`, placed after `grainSection` and before `recipesAndAddonsSection`, using
  `InspectorGroup(title: "History")`.
- Rows newest-first: label (`.caption`), relative time on the right (`.caption2`, `.secondary`; `Text(date, style: .relative)`
  or a `RelativeDateTimeFormatter` string — no timers). Current step: amber text/bar like other selected states. Steps after the
  cursor (redo-able): 45% opacity. Clicking a row → `model.jumpToHistoryStep(index)`.
- Fixed max height ~200 pt with its own `ScrollView`; shows "No edits yet" when the active frame has no history.
- Expose what the view needs from the model as read-only computed properties (e.g. `activeHistorySteps`, `activeHistoryCursor`).
- **No `@State`** (CommandLineTools builds lack SwiftUIMacros). Keep any UI state on the model.

## 6. Constraints

- Swift 6 strict concurrency; `DarkroomViewModel` is `@MainActor @Observable`.
- Surgical: don't reformat or restructure Phase 1 code beyond what's named here. Keep Phase 1 behaviour (per-frame edits,
  defaults on import, missing-add-on handling, offline frames, save on quit) intact.
- No new dependencies or targets. Don't touch shaders, render pipeline, Microscope3D*, README/METHODOLOGY/HANDOFF/TODO.
- Never write, move or delete photo files. Do not commit.

## 7. Acceptance

1. `swift build` and `swift build -c release` succeed with no new warnings in touched files; full `swift test` green.
2. Manual (orchestrator/user): drag Exposure, wait, drag Halation → two steps; ⌘Z twice → back to Import defaults and the image
   matches; ⇧⌘Z re-applies; change a setting after undo → redo tail gone. Two frames keep separate histories. Quit and relaunch
   → history list and ⌘Z still work. Changing RAW WB then ⌘Z reloads the frame with the previous decode mode. Apply a recipe →
   one "Recipe: …" step.
