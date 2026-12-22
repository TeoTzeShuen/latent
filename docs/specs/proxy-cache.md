# Proxy cache + batch preview generation — Spec

Status: implemented 2026-12-21 (`cb2158c`). Builds on the catalog work (Phases 1–3, `docs/specs/catalog-phase{1,2,3}.md`,
commits `bc39e52`, `6907e5d`, `a9fad71`).

## 1. Goal

1. **Batch previews on import.** Importing 2+ RAWs offers "Generate previews and thumbnails for all N photos". It decodes each
   RAW once, makes its editing proxy and Light Table thumbnail, then drops the full decode. A menu command does the same for any
   frame that has no thumbnail.
2. **Proxy cache.** The ~1400 px editing proxies of the last N photos stay in RAM (default **24**, user-configurable in Settings).
   Opening a cached photo is instant: no decode, no "Decoding linear RAW…" overlay.
3. **Full-res decode only when needed.** Editing (sliders, before/after, grain microscope, 3D cutaway, thumbnails) only ever uses
   the proxy, which is decoded half-size (§9). A photo's full-resolution decode happens on its first Develop / Export (except
   HDR bracket merges and `.raf`, which keep today's full decode on open).

## 2. Facts about the current code (read before changing it)

- `RenderWorker` actor (top of `Sources/Latent/DarkroomViewModel.swift`) owns `fullImage: LinearImage?`, `proxySession`,
  `fullSession`, `developedCache`, `activeFrameID`, `latestLoadGeneration`.
  - `loadFrame(...)` decodes the **full** RAW (`RawLoader.load` / `mergeExposureBrackets` / `makeSyntheticChart`), makes
    `proxy = img.downsampled(maxLongEdge: 1400)`, builds `proxySession`, renders, and keeps `fullImage = img`.
  - Every editing method (`renderProxy`, `renderMicroscope`, `extractMicroscope3D`, `makeThumbnail`) uses `proxySession` only.
  - `developFullRes` needs `fullImage` (throws `.cancelled` if nil); `exportImage` reuses `developedCache` or calls `developFullRes`.
- `LinearImage` is float32 RGBA, 16 bytes/pixel: a 60 MP decode ≈ 960 MB, a 1400×933 proxy ≈ 21 MB.
- `DarkroomViewModel` (`@MainActor @Observable`): `runFrameLoadLoop` drives loads (generation counter, `pendingLoadFrameID`,
  stale-result checks); `isLoadingFrame` gates rendering and shows the "Decoding linear RAW…" overlay (`DarkroomViews.swift` ~52);
  `developFullResolution` / `presentExportPanel` call the worker with `developBannerText` / `developProgress` UI;
  `currentPreviewOptions` builds `RenderOptions` from the **live** parameters; `scheduleThumbnailUpdate`, `thumbnails`,
  `catalogStore.savePreview`, `importFiles`, `mergeBracketFiles`, `removeFrame`, `reloadActiveFrameForDecodeChange`,
  `coerceMissingAddons`, `defaultFrameEdit`, `frames[i].edit` (stored per-frame `CatalogFrameEdit`).
- `RawLoader.load(url:colorSpace:decodeMode:highlightMode:halfSize:)` — `halfSize` was added by the measurement job (default
  false). See §9 for whether it is used.

## 3. Core (FilmSimCore) — pure, unit-tested

### 3.1 `Sources/FilmSimCore/LRUCache.swift`

```swift
public struct LRUCache<Key: Hashable, Value> {
    public private(set) var capacity: Int          // >= 0; 0 = stores nothing
    public init(capacity: Int)
    public var count: Int { get }
    public mutating func value(for key: Key) -> Value?   // marks key most-recently used
    public func peek(_ key: Key) -> Value?               // no recency change
    public mutating func insert(_ value: Value, for key: Key)  // replaces + marks MRU; evicts LRU beyond capacity
    @discardableResult public mutating func removeValue(for key: Key) -> Value?
    public mutating func removeAll(where shouldRemove: (Key) -> Bool)
    public mutating func setCapacity(_ capacity: Int)    // shrinking evicts LRU entries immediately
}
```
Simple implementation is fine (dictionary + array order; N ≤ a few hundred).

### 3.2 `Sources/FilmSimCore/RecipeRenderOptions.swift`

```swift
extension DarkroomRecipe {
    /// RenderOptions equivalent to applying this recipe to the darkroom (same nil → default rules as the app's
    /// assignParameters: halationModel nil → .fresnelFFT, illuminantPreset nil → .blackbodyDaylight, opticalFilter nil → .none,
    /// scannerProfile nil → .statusM, lutInputSpace nil → .srgb, developerExhaustion/pushPull/callier/enlarger*/microDir nil → 0,
    /// chiefRayTilt nil → false, whiteBalanceKelvin nil → nil (stock-native), whiteBalanceDuv passed through, shutterSeconds nil →
    /// nil (auto/EXIF), seed nil → 42).
    public func renderOptions(grainMode: GrainMode) -> RenderOptions
}
```
Cross-check every field against `currentPreviewOptions` and `assignParameters` in the view model so the mapping matches what the
darkroom would render after `applyFrameEdit(edit)`.

### 3.3 Tests — `Tests/FilmSimCoreTests/ProxyCacheCoreTests.swift`

1. LRU: capacity 2, insert a, b, c → a evicted; `value(for: b)` then insert d → c evicted (b was touched); `peek` doesn't touch;
   `setCapacity(1)` keeps only the MRU; capacity 0 stores nothing; `removeAll(where:)`.
2. `renderOptions`: a recipe with only required fields → options with the documented defaults; a recipe with every optional set →
   each carried through; `grainMode` passed through.

## 4. App — decoding off the render worker

New `actor RawDecodeQueue` (in `DarkroomViewModel.swift` next to `RenderWorker`, or a new file in `Sources/Latent/`):

```swift
struct FrameSource: Sendable, Hashable { let url: URL?; let bracketURLs: [URL]?; let decodeMode: RawDecodeMode; let highlightMode: RawHighlightMode }
struct DecodedFrame: Sendable { let proxy: LinearImage; let full: LinearImage?; let fullWidth: Int; let fullHeight: Int; let metadata: RawImageMetadata }

actor RawDecodeQueue {
    /// Decodes one frame. keepFull == true returns the full image too (memory: one full decode at a time).
    func decode(_ source: FrameSource, proxyMaxEdge: Int, keepFull: Bool) throws -> DecodedFrame
    func decodeFull(_ source: FrameSource, cancelFlag: AtomicCancelFlag) throws -> LinearImage
}
```
- Same decode calls as today's `loadFrame` (brackets → `mergeExposureBrackets`, url → `RawLoader.load`, nil → synthetic chart),
  `colorSpace: .linearDisplayP3`.
- Serial (an actor) so at most one LibRaw decode is in memory at a time, and decoding never blocks the render worker: you can keep
  editing while the batch runs.
- A decode whose task or develop was cancelled while it waited its turn is dropped, so photos that are only passed aren't decoded. One that has
  started is finished.
- The proxy-only path follows §9.

## 5. App — render worker changes

- Key: `struct ProxyCacheKey: Hashable { frameID: UUID; decodeMode; highlightMode; stamp }`, where `stamp` is the file's size and modification date
  (`FileStamp`), so a file saved again by another app is decoded again. Entry: `DecodedFrame` with `full` set to nil
  (never cache full images).
- Worker owns `proxyCache: LRUCache<ProxyCacheKey, DecodedFrame>` and `activeSource: FrameSource?`.
  `func setProxyCacheCapacity(_ n: Int)`, `func hasCachedProxy(_ key: ProxyCacheKey) -> Bool`,
  `func removeCachedProxies(frameID: UUID)`.
- `loadFrame` no longer decodes. New shape (keep the generation logic):
  `loadFrame(frameID:generation:key:source:decoded:proxyMaxEdge:initialOptions:) throws -> LoadedFramePayload?`
  - `decoded != nil` → use it; insert a proxy-only copy into the cache (unless `key == nil`, i.e. the HDR chart).
  - `decoded == nil` → use `proxyCache.value(for: key)`; if missing throw a small `RenderWorkerError.proxyNotCached` (the VM then
    decodes and retries once).
  - Build `proxySession` from the proxy, render, set `activeFrameID`, `activeSource = source`, `fullImage = decoded?.full`
    (nil on a cache hit), `fullSession = nil`, `developedCache.clear()`.
  - Payload `fullWidth/fullHeight/metadata` come from the `DecodedFrame` (cache hits must report the true full-res size).
- `func needsFullImage(frameID: UUID) -> Bool` — true when `activeFrameID == frameID` and there is neither a `fullImage` nor a
  `fullSession` (which has its own copy, so `fullImage` is dropped once it exists). `func setFullImage(_ img: LinearImage, frameID: UUID)` — ignored unless
  still the active frame.
- `func makeBatchThumbnail(proxy: LinearImage, options: RenderOptions, maxLongEdge: Int) throws -> Data` — builds a **temporary**
  `FilmRenderSession` for that proxy (never touches the active session/frame), renders with `renderTexture(options:)`, encodes via
  `PreviewThumbnail.jpegData` with the reused CIContext, discards the session.
- `func unload(generation:)` when the photo is closed, and `func releaseFullResolution(keepingDeveloped:)`: everything at full resolution is
  freed when another photo is opened. On the Light Table, with another photo in focus, only the developed picture is kept.
- `func cacheBatchProxy(_ decoded: DecodedFrame, key: ProxyCacheKey)` — inserts a proxy-only copy.

## 6. App — view model

### 6.1 Loading (`runFrameLoadLoop`)

For each pending frame: build `source` + `key` (key nil for the chart). If `!(await worker.hasCachedProxy(key))`: set
`isDecodingRaw = true`, `decoded = try await decoder.decode(source, proxyMaxEdge: 1400, keepFull: <§9>)`, `isDecodingRaw = false`;
re-check staleness after every `await` (generation / `pendingLoadFrameID` / `activeFrameID`, as the loop already does). Then
`worker.loadFrame(...)`; on `proxyNotCached` decode and retry once. Keep the existing offline / "File not found" handling.

- New `var isDecodingRaw: Bool`; the "Decoding linear RAW…" overlay shows on `isDecodingRaw` instead of `isLoadingFrame`
  (`isLoadingFrame` keeps gating renders). A cache hit shows no overlay.
- While another photo loads, the canvas keeps the last one, unchanged, for at most 0.15 s, so cached photos replace each other without a flicker. After
  that it shows the new photo's saved Light Table preview (`loadingPreview`; only in Film view), or nothing. Crop, Develop and the microscope wait
  for the photo.

### 6.2 Develop / Export

Before calling `worker.developFullRes` / `worker.exportImage`: `if await worker.needsFullImage(frameID, options)` → show the develop
banner as "Decoding full-resolution RAW…" (progress 0, cancel button still works — if cancelled during the decode, discard the result),
`let full = try await decoder.decodeFull(source, cancelFlag:)`, `await worker.setFullImage(full, frameID:)`, then continue as today.

### 6.3 Settings

- `var proxyCacheCapacity: Int` persisted in `UserDefaults` key `"proxyCacheCapacity"` (default 24, clamp 0…200). `didSet` →
  save + `worker.setProxyCacheCapacity`. Pass it to the worker at bootstrap.
- `LatentApp`: add a `Settings { LatentSettingsView(model: model) }` scene (⌘, comes with it). The view: a `Stepper` (or Slider)
  "Keep previews of the last N photos in memory" bound to the model, and a caption with the estimate
  `"≈ \(N * 22) MB of RAM"` and "0 turns the cache off". `@Bindable var model` only — **no `@State` / `@AppStorage`**
  (CommandLineTools-only builds lack the SwiftUI macros).

### 6.4 Batch preview generation

- `func generatePreviews(for frameIDs: [UUID])`: runs a cancellable `Task` over the frames in order, **skipping** offline frames,
  the HDR chart, and frames that already have both a cached proxy and a thumbnail. For each frame:
  1. If the proxy is cached use it, else `decoder.decode(source, proxyMaxEdge: 1400, keepFull: false)` → `worker.cacheBatchProxy`.
  2. Options: `(frame.edit ?? defaultFrameEdit()).settings` with missing add-ons coerced (if the stock isn't installed use the first
     stock; if the print paper / LUT isn't installed use `.scanner` — a pure helper, don't touch live parameters) →
     `.renderOptions(grainMode:)` using the same grain mapping as `currentPreviewOptions`.
  3. `worker.makeBatchThumbnail` → `catalogStore.savePreview` → `thumbnails[id] = NSImage(data:)`; update
     `frames[i].fullWidth/fullHeight` from the decode; `scheduleCatalogSave()`.
  4. A failing frame is skipped (count it); continue with the next.
- State for the UI: `var batchProgress: (done: Int, total: Int)?`, `var batchFailures: Int`, `func cancelBatchPreviews()`.
  Only one batch at a time (a new request while running appends its frames to the queue or is ignored — pick the simpler; say which).
- When done: `statusNotice = "Generated previews for N photos."` (+ " M failed." if any).
- Status bar (`TelemetryStatusBar` in `DarkroomViews.swift`): while `batchProgress != nil` show
  "Generating previews d/t" with a small `ProgressView(value:)` and a Cancel button, styled like the develop progress.

### 6.5 Triggers

Superseded by `light-table-grid.md` §6: there is no alert, previews build in the background, and the menu item is "Build Missing Previews".

- `importFiles` / Finder "Open With": if **2 or more** new RAW frames were added (not counting re-imports of existing frames or
  bracket merges), after the import show an `NSAlert`: message "Generate previews for N photos?", informative text "Latent decodes
  each RAW once to build its thumbnail and editing preview. The last \<capacity> stay in memory so they open instantly.", buttons
  **Generate Previews** (default) and **Later**. Generate → `generatePreviews(for: newFrameIDs)`.
- Menu (`CommandMenu("Darkroom")` in `LatentApp.swift`): "Generate Missing Previews" → all online, non-chart frames without a
  thumbnail; disabled while a batch runs or when there are none.

### 6.6 Housekeeping

- `removeFrame` → `worker.removeCachedProxies(frameID:)`.
- A RAW WB / Highlights change simply uses a new cache key (old entries age out via LRU; undo back to the old mode hits the cache).
- Locate… on an offline frame → `worker.removeCachedProxies(frameID:)` (the file may differ).

## 7. Constraints

- Swift 6 strict concurrency. `DarkroomViewModel` is `@MainActor @Observable`. Keep worker methods synchronous (no `await` inside
  `RenderWorker`) — the VM orchestrates decoder ↔ worker so actor reentrancy can't interleave half-finished loads.
- No `@State` / `@AppStorage` / other SwiftUI property-wrapper macros (CommandLineTools-only builds).
- Surgical changes; keep catalog Phases 1–3 behaviour (per-frame edits, history/undo, offline/Locate, thumbnails, save on quit).
- No new dependencies or targets. Don't touch shaders, the film pipeline, Microscope3D*, README/METHODOLOGY/HANDOFF/TODO/specs.
- Never write, move or delete photo files. Do not commit.

## 8. Acceptance

- `swift build`, `swift build -c release` clean of new warnings in touched files; full `swift test` green.
- Manual (user): import 10 RAWs → prompt → Generate → thumbnails fill in one by one with progress and Cancel in the status bar, the
  app stays responsive; clicking between generated photos opens them with no decode overlay; Develop on one shows "Decoding
  full-resolution RAW…" then develops; Settings (⌘,) changes N and persists; N = 0 → every open decodes again (old behaviour).

## 9. Half-size proxy decode — ADOPTED

Measured on two ~42 MP Sony ARWs (5320×7968): release-build decode **0.09 s vs 0.65 s (≈7×)**, decode buffer 170 MB vs 678 MB,
identical 935×1400 proxies; rendered proxy difference mean 0.1–0.5 / p99 ≤ 4 code values (8-bit), signed bias within ±0.1, metadata
and highlight headroom identical; renders visually indistinguishable. `RawLoader.load(..., halfSize: Bool = false)` already exists
(sets LibRaw `half_size = 1`; ignored for EXR/TIFF, linear DNG and `.gpuBayer`).

Rules:
1. **Proxies are decoded half-size**: `RawDecodeQueue.decode(_, proxyMaxEdge:, keepFull: false)` calls
   `RawLoader.load(..., halfSize: true)` then `downsampled(maxLongEdge: 1400)`. This applies to both the interactive cache-miss
   open and the batch pass. So opening an uncached photo no longer keeps a full image either: **every** photo's full-res decode
   happens at its first Develop / Export (§6.2), via `decodeFull` (full-size, as today).
2. **Exceptions — decode full-size and keep it (`keepFull: true`, today's behaviour):**
   - HDR bracket merges (`mergeExposureBrackets` has no half-size path, and the merge is expensive — keep its result);
   - Fujifilm `.raf` (X-Trans half-size is untested here);
   - the synthetic HDR chart (cheap, never cached).
   EXR/TIFF, linear DNG and `.gpuBayer` are already full-size inside `RawLoader`; treat them like any other file (`keepFull: false` is
   fine — they get decoded again at Develop).
3. **True full-res size.** `DecodedFrame.fullWidth/fullHeight` and the payload sizes must be the size the **full** decode would
   produce (they drive `activeFullSize`, the microscope FOV mapping and the Light Table size label). When `halfSize` takes effect,
   `RawLoader` records the full output size in the metadata: add `fullWidth: Int?` / `fullHeight: Int?` to `RawImageMetadata`
   (nil when not half-size), taken from LibRaw's `sizes` (`width`/`height`, swapped when `sizes.flip` rotates by 90°, i.e. flip
   values 5 or 6) — **verify** this equals the full decode's `LinearImage.width/height`.
   - Test (in `ProxyCacheCoreTests.swift`): for each of `samples/sampleLarge.ARW` and `samples/sampleiPhone.dng`, full vs half decode
     → `half.metadata.fullWidth/fullHeight == (full.width, full.height)`. The samples are gitignored, so guard the test with
     `.enabled(if: FileManager.default.fileExists(atPath: …))` (path relative to the package root, e.g. via `#filePath`).
4. Develop/Export keep using the full decode; nothing about final output changes.
