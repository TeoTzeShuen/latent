# Batch export: Spec

Status: implemented 2026-12-23, agreed with the user before, section 9 included (outcomes and differences in §7). Builds on `light-table-grid.md` (tabs, selection) and `crop.md` (export crop).

## 1. Goal

A third tab, **Export**, develops the photos selected in the Light Table at full resolution and saves them to a folder, in one go.

Done when you can select 50 photos, choose a folder and JPEG 2048 px, press Export, keep editing in the Darkroom meanwhile, and find 50
correct files, with a clear list of anything that failed.

## 2. Decisions (user, 2026-12-23)

1. **One batch at a time.** The tab shows exactly the selection. A second batch waits until the first is done.
2. **Formats:** TIFF 16-bit, TIFF 32-bit float, PNG 16-bit and, new, JPEG with a quality slider.
3. **Size:** full size, or a long edge in pixels. Always developed at full size, then scaled down. No sharpening.
4. **Colour space:** Display P3 or sRGB. JPEG starts on sRGB, the others on P3; the choice is remembered per format.
5. **Optional second version** of each photo from the same develop, with its own format, size, colour space and subfolder.
6. **Destination:** a chosen folder, remembered, plus an optional subfolder named per batch.
7. **Names:** photo name + film ID, as today (`DSC01234_portra400.tiff`). No naming settings.
8. **Existing files:** asked once before the start: Keep Both, Replace, Skip or Cancel, for all of them.
9. **Capture details** are written into the files. GPS location only with a checkbox, off by default.
10. **Photos without a film** get the default film. The tab says how many there are and offers to leave them out.
11. **Everything is locked at the start.** Later edits don't change a running batch.
12. **Develop goes first:** the batch finishes its current photo, the Develop runs, the batch continues by itself.
13. **Quitting asks:** finish then quit, cancel and quit, or stay. Nothing resumes at the next launch, also not after a crash.
14. **The Darkroom's save dialog stays** for one photo and gets the same formats, size, colour space and location checkbox.

## 3. The tab

```
[Light Table | Darkroom | Export]        Export · 48 photos                         [Export 48 Photos]
+----------------------------------------------------------------+-------------------------------+
| ! 4 photos have no film chosen.                    [Leave Out] | Version 1                     |
|                                                                |  Format, Quality, Size, Colour|
| [thumb] DSC01234   Portra 400    5320 x 7968    waiting        | [ ] Also save a second version|
| [thumb] DSC01235   Tri-X 400     4000 x 4000    42 %           |  Format, ..., Subfolder       |
| [thumb] DSC01236   E100          5320 x 7968    done           | Destination                   |
|                                                                |  Folder [Choose…], Subfolder  |
|                                                                | [ ] Include GPS location      |
+----------------------------------------------------------------+-------------------------------+
```

- **Before the start** the list follows the Light Table's selection, in its order. Size is the size after crop, before scaling.
  A line above it says so, with a Change Selection button that goes to the Light Table (added 2026-12-24). The batch's headline replaces it.
- **Nothing selected:** an empty tab with "Use All 48 Photos in Picks" (the open list's name and count).
- **While running** the list is the locked batch, whatever is selected meanwhile. Settings are disabled and the button becomes Cancel.
  Above the list: "12 of 48 · about 6 min left" (from the third photo on).
- **In the other tabs** the existing export capsule shows "Exporting 12 of 48" with Cancel; clicking the text opens the Export tab.
- **Afterwards** the results stay until New Batch or the next Export: counts, Show in Finder, and Retry Failed if any failed.
- **⇧⌘E** in the Light Table opens the tab. In the Darkroom it still opens the save dialog.
- Subfolder is prefilled with the roll's name when the Light Table shows a roll, otherwise empty.
- Second version starts as JPEG, 2048 px, quality 90, sRGB, subfolder "JPEG 2048".
- The Light Table's single-letter keys, Delete and film strip do nothing here. The app never launches into this tab: the selection isn't
  saved, so it opens the Light Table instead.

## 4. Running a batch

- **Checks before the start, in one dialog at most:** the folder is there and writable; how many files exist already; enough free space.
  A 42 MP TIFF takes about 250 MB in 16-bit and 510 MB in 32-bit, so 100 of them can fill a disk. TIFF sizes are calculated uncompressed;
  PNG and JPEG are only estimated. Too little space is a warning, not a block.
  Free space is the figure Finder shows (`volumeAvailableCapacityForImportantUsage`), which counts what macOS clears by itself, such as local
  Time Machine snapshots. Measured here: 171 GB, against 17 GB of plain free space. That key returns 0 on network and some external disks, so
  the larger of it and `volumeAvailableCapacity` counts.
- **Per photo:** decode, develop, crop, then per version: scale, convert colour, write. One photo in memory at a time. A photo already
  developed in the Darkroom with the same settings is reused. The batch leaves nothing in the Darkroom's cache.
- **Not exported, listed with the reason before the start:** missing files, and photos whose film, paper or LUT add-on isn't installed.
  Thumbnails show a stand-in for those, but a stand-in must not end up in a finished file unnoticed.
- **A photo that fails** is marked with its reason and the batch goes on. A full disk or a vanished folder stops the batch, because every
  further photo would fail too.
- **Cancel** stops the current photo and keeps finished files. A photo's files appear only when complete (as today).
- **Names within the batch:** two photos that would get the same name (`DSC0001` from two folders) always get -2, without asking.
  Names are compared ignoring case. Keep Both uses the same number for both versions. Skip leaves out single files, and a photo is
  not developed when none of its files is needed.
- **A file that turns up after the check** is never replaced: the new one gets the next number.
- **Files in the catalog are never replaced**, even with Replace.
- **Develop or a single export during a batch** shows "Starts after DSC01235" with Cancel, then runs before the next photo.
- The Mac doesn't fall asleep while a batch runs (closing the lid still does it). At the end the Dock icon bounces once if Latent is in the background.

## 5. The files

- **Scaling:** area average in linear light (`LinearImage.downsampled`, exists), after the crop. Never enlarges.
- **sRGB:** converted from linear P3 before encoding; colours outside sRGB are clipped per channel. 32-bit float stays linear and unclipped.
- **JPEG:** 8-bit, profile embedded, quality 0–100, default 90.
- **Capture details**, read from the original at export, not from the catalog: date and time zone, make, model, lens, ISO, shutter,
  aperture, focal length. A missing date stays missing (the catalog falls back to the file's date, which would be wrong here). Orientation is
  not copied, because the pixels are already upright. An HDR merge takes the details of its first photo.
- Not written: author, serial numbers, maker notes, film name.
- Checked 2026-12-23 with an ARW and an iPhone DNG: ImageIO keeps these fields and GPS in JPEG, TIFF and PNG.

## 6. Code

- `FilmSimCore/ImageExporter.swift`: JPEG, colour conversion, capture details. An `ExportSettings` value (format, quality, long edge, colour space,
  location) shared by the tab and the save dialog.
- `FilmSimCore/ExportPlan.swift` (new): from photos, settings, existing names and the user's choice to a list of files. Pure, unit-tested.
- `FilmSimCore/ExportFiles.swift` (new): folder names, free space, and moving finished files to their names without replacing others.
- `DarkroomViewModel+Export.swift`: `runExport` splits into "develop" and "write", used by both paths. The batch loop, the "Develop goes first"
  turn-taking and quitting go into a new `BatchExport.swift`.
- Settings come from `batchRenderOptions(for:).forDevelop`, so a batch must match a single export of the same photo exactly.
- `LatentTab` gets `.export`. About 40 places compare with `.lightTable` or `.darkroom` and assume there are only two; each needs a look.
- `Views/Export/`: the tab. No new dependencies, no catalog change.
- The command line tool stays as it is.

## 7. Phases

| Phase | Contents | Check |
|---|---|---|
| **E1 Files** | JPEG, size, sRGB, capture details, save dialog | Colour patches per format and space read back right; fields kept; no GPS unless asked; today's exports have identical pixels |
| **E2 Engine** | Plan, batch loop, failures, Develop goes first, quitting | Batch and single export give identical pixels; clashes, cancel, full disk, missing photo and add-on tested; memory stays flat over 20 photos of 42 MP |
| **E3 Tab** | Interface, capsule, ⇧⌘E, README | Screenshots; the run in §1 done in the test app |

E1 is useful by itself.

**Outcome of E1 (2026-12-23):**

- Full-size P3 exports in TIFF 16-bit, TIFF 32-bit float and PNG have the same pixels as before, checked with a 12 MP and a 42 MP photo.
- `ImageExporter.export(_:to:settings:details:)` writes one file; `CaptureDetails(of:)` is read before the develop, so a drive unplugged
  meanwhile doesn't lose them. `ExportSettingsView` is the form for the save dialog and the tab.
- ImageIO keeps the time zone when writing, but doesn't report it for raw files. Latent reads that tag itself in raw files built like a TIFF
  (DNG, ARW). Others, such as CR3 and RAF, are written without a time zone.
- JPEGs end in `.jpeg`: the open save dialog puts that ending there by itself and can't be told otherwise.
- Below quality 100, macOS stores the colours of a JPEG at half the resolution (4:2:0), which softens colour grain a little. At 100 it doesn't,
  and the file is about 4.5 times as large as at 90.

**Outcome of E2 (2026-12-23):**

- The engine is complete but has no interface yet: `checkBatch` locks the photos and reports what is missing, taken or too large, `startBatch`
  runs them, and `model.batch` keeps states, progress and results.
- `advance()` in `BatchExport.swift` alone decides what runs next: a waiting Develop or single export first, then the next photo.
- The same files as a single export, checked byte for byte: edited, cropped and tilted, never edited, print, LUT, HDR merge, and raw files of
  12 and 42 MP.
- 20 photos of 42 MP as JPEG took 110 s (M4). Memory between photos stayed at 2.2 GB, with peaks of 5.0 GB.
- Names: the second version's subfolder lies inside the batch's. Two versions with the same folder and file ending can't start. With Replace,
  a photo whose name belongs to a catalog file gets the next free number.
- "The file that is there" means the one seen at the check: if it has changed since, it isn't replaced either.
- Add-ons are locked too, as a copy: removing or changing one doesn't affect a running batch.
- Before each photo that needs a develop, the Darkroom's full-size decode is freed, so a Develop during a batch decodes again.
- On a full ExFAT disk ImageIO reported success for PNG and JPEG files whose end was missing. `ImageExporter` now writes those itself.
- After a full disk or a vanished folder, Retry Failed also takes the photos the batch didn't get to; after Cancel only failed ones.

**Outcome of E3 (2026-12-23):**

- The run in §1, done in the test app: 50 photos (21 of 42 MP, 29 of 12 MP) as JPEG 2048 px took 7 minutes, with two photos edited and one developed
  in the Darkroom meanwhile. All 50 files were right, also that of a photo edited after the start.
- With 400 photos in the list and a batch running, the main thread was busy 3 % of the time.
- `ExportTab.swift` has the tab's choices, its rows and the question before the start; `Views/Export/` only shows them.
- After the end the failed photos come first in the list, and photos that were left out stay in it with their reason. After a stop the button is
  called Retry, because it also takes the photos the batch didn't get to.
- Results stay until New Batch only, and the settings are locked as long: there is no Export button next to results. The x on the message in the
  other tabs hides just the message.
- Coming from the Darkroom, the selection stays if the open photo is in it. Otherwise the tab shows the open photo.
- "Leave Out" takes the photos out of the selection. It is missing when no photo has a film, because nothing would be left.
- The tab has settings of its own, apart from the save dialog's. The subfolder isn't remembered; it follows the roll that is shown.
- The Light Table's sidebar is shown here too. Undo is off, because the change would be out of sight.
- With three tabs the Darkroom's toolbar is too wide for small windows: below 1420 points the tabs are icons, and below 1290 only the zoom
  presets are left of the zoom control.
- A reason for leaving out a photo names a missing add-on by its ID: neither the catalog nor a recipe holds its name.
- A disk that doesn't support `fsync`, such as some network ones, no longer makes an export fail.

## 8. Not in this version

Queue of batches, resuming, naming templates, saved export presets, HEIC, AVIF, sharpening, Rec.2020, watermarks, contact sheets,
saving next to the originals, batch export in the command line tool.

## 9. Assumed, not asked

- Photos with a missing add-on are left out instead of exported with a stand-in (§4). A single export today only warns.
- A single export started during a batch also goes first, like Develop.
- A failed photo doesn't stop the batch.
- Default JPEG quality 90; second version 2048 px.
- Capture details also go into the single export's files.
