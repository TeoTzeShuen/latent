# Light Table grid: Spec

Status: implemented 2026-12-21 (see §12). Covers the grid only. Cropping and batch export are separate, later work.
Builds on `catalog-phase{1,2,3}.md`, `proxy-cache.md` and `liquid-glass.md`.

Mockup: open `light-table-grid/mockups/light-table.html` in a browser. It is clickable and takes the keyboard shortcuts in §5.
Add `#batch`, `#loupe`, `#compare`, `#picks`, `#importing`, `#empty` or `#darkroom` to the address to start in that state. The photos
and screenshots beside it are gitignored; names, dates and rolls are invented. The exposure buttons change the number, not the picture.

## 1. Goal

Latent becomes a pipeline in one window: **Light Table** (choose photos and give them a film) → **Darkroom** (today's editor) →
export. The Light Table is a full-window grid, not a sidebar or a second window.

It is done when you can import a folder of 300 RAWs, cull it to the keepers from the keyboard, give the keepers a film in one
click, and open any of them in the Darkroom without leaving the window.

## 2. Decisions

1. **Two tabs in the toolbar: Light Table and Darkroom.** Both names are already in the app. The switch sits in the same place in both
   tabs. Export can become a third tab later; no placeholder ships now.
2. **Selecting is not opening.** Today selecting a frame decodes it. In the grid, a selection is only a set of photos. A photo is
   decoded for editing when the Darkroom opens it.
3. **One list, two views.** The Darkroom's sidebar shows the grid's current list (same source, filters and order), so you can filter to
   picks and step through only those.
4. **Flags and stars, no colour labels.** Flags for the keep/reject pass, stars for ranking.
5. **Rolls are the user's albums.** A photo can be in several rolls. Folders are listed too, read from file locations.
6. **Thumbnails show the film look, without grain** (§3). Grain stays in the Darkroom, Develop and export.
7. **Latent still never writes, moves or deletes photo files.** Rejecting and removing only change the catalog. Flags and stars live in
   the catalog, not in the RAWs or XMP files.
8. **The catalog stays JSON** (§3).

## 3. Measurements behind the design

Apple M4, release build, 2026-12-21. Photos: 42 MP Sony ARW and 12 MP iPhone DNG, the DNGs mostly on a network share.

| What | Result | Consequence |
|---|---|---|
| Render one thumbnail with preview grain (Portra 400) | about 650 ms at 640 px **and** at 1400 px | Too slow for a grid |
| Same render without grain | 4 ms at 640 px, 13 ms at 1400 px | Grid and loupe render without grain |
| Half-size RAW decode | 0.16–0.9 s, usually 0.3–0.7 s | First previews for 300 photos take about 2–4 minutes, so they run in the background |
| Small preview embedded in the file | ARW: yes (1616 px). The 3 DNGs tested: none | Cells need a placeholder; embedded previews can only be a shortcut |
| Save / load a 5,000-frame catalog (11 MB) | 55 ms / 48 ms | No database. Move saving off the main thread |
| Resolve one file bookmark | about 3 ms | 16 s at launch for 5,000 photos if done up front, as now. Do it in the background |

The app also loads every thumbnail into memory at launch. At grid resolution (about 1.2 MB each once decoded) that would be about 6 GB for
5,000 photos, so thumbnails load as cells appear and are dropped when memory is needed.

## 4. Layout

**Toolbar.** Tabs, thumbnail size (where the Darkroom has zoom), title ("All Photos", "21 photos · 6 selected"), preview progress when
running, search in file names and comments, film strip toggle, "…" menu, inspector toggle. No Develop button here.

**Sidebar.**
- *Library:* All Photos, Last Import, and Missing Files (only when there are any).
- *Rolls:* create, rename, reorder, delete. Drag photos onto a roll to add them.
- *Folders:* every folder that holds a catalog photo. Read-only.
- *"+":* Add Photos or Folder…, New Roll, New Roll from Selection, Merge HDR Brackets…, HDR Test Chart.

**Filter row.** Picks / Unflagged / Rejects (combine freely), minimum stars, film (including "Not edited yet"), camera, Agent (Any, "Agent can edit", "Edited by agent"; hidden while agents are off unless a photo has undoable agent edits), Clear filters,
and on the right the sort order: capture time (default), date added, file name, rating. Filters stay on when you change source.

**Grid.** Sorted by capture time, photos are grouped under day headers (View ▸ Group by Day turns this off). A cell shows the whole
photo uncropped, file name, film tag (only once edited, same colours as the film strip), stars, a flag badge, and a small badge when agents may edit the photo. Rejects are dimmed. Selected
cells are lighter; the focused photo has an amber ring. Missing files keep their thumbnail with a badge and "Locate…".

**Film strip.** The Darkroom's strip, in the same place. It previews every film on the focused photo; one click applies it to the whole
selection. The caption says how many photos that is.

**Inspector.** Cull (flag, stars), Comment (by the user or an agent; Escape or a click elsewhere saves it), Look (film, exposure ±⅓ EV,
copy, paste, reset), MCP ("Allow agent edits" switch, showing "Mixed" when selections differ, plus "Last agent edit" and "Undo Agent Edits" when undoable; hidden while agents are off unless something is undoable), Info (capture details, folder, rolls). With several photos selected, differing values read "Mixed"; the exposure
buttons shift each photo from its own value.

**Loupe.** Fills the grid's area. One photo selected: that photo, large. Two to four: side by side. Five or more: one at a time, with the
arrow keys staying inside the selection. A bar below has reject, pick, stars and position.
- `\` shows the photo without the film look.
- `Z` zooms in to check focus, using the half-size decode without film look. It takes as long as a decode (0.2–0.9 s) the first time.
- After a flag or star the loupe moves to the next photo (Settings ▸ "Advance after rating", on by default). It never advances side by side.
  When a filter hides a compared photo, the focus stays among the others; when none is left, the loupe closes with nothing selected.

**Empty catalog.** A drop zone. The HDR test chart no longer loads by itself.

## 5. Selection and keys

Click, ⌘-click, ⇧-click, drag a rectangle, ⌘A, arrows, ⇧-arrows. Actions apply to the whole selection in the grid, and to the focused
photo in the loupe, also side by side.

| Key | Action | Key | Action |
|---|---|---|---|
| `G` | Light Table | `P` / `X` / `U` | Pick / reject / unflag |
| `D`, Return, double-click | Open in Darkroom | `1`–`5`, `0` | Stars, clear stars |
| Space | Loupe on/off | ⇧⌘C / ⇧⌘V / ⇧⌘R | Copy / paste / reset settings |
| Esc | Leave loupe, then deselect | ⌥⇧⌘V | Paste without exposure and white balance |
| ⌘Z / ⇧⌘Z | Undo / redo | ⌫ | Remove from roll, or from the catalog |
| ⌘F | Search by file name | `A` | Allow / close agent edits (Light Table) |

- A held key acts once; only the arrow keys repeat.
- Single-letter keys must not fire while typing in search or a roll name. `M` and `\` keep their Darkroom meaning there.
- ⌘D stays Develop and only works in the Darkroom.
- With several photos selected, Darkroom opens the focused one.

**Undo.** In the Light Table ⌘Z undoes the last Light Table action as one step, however many photos it touched: flags, stars, looks, roll
changes, removals, agent permissions, and **Undo Agent Edits** (which restores each photo's user version per kind while keeping newer user changes). Closing permissions at session end clears earlier permission undo entries so ⌘Z cannot reopen them. The undo list lasts until quit. A photo whose look was changed afterwards in the Darkroom or its sidebar is left alone, and
the message says so, so undo can't overwrite newer work. Look changes also add one normal step to each photo's own history. The Darkroom's ⌘Z is unchanged.

**Removing.** ⌫ in a roll removes from the roll. In All Photos, folders and Last Import it removes from the catalog, after a confirmation that
gives the count and says the files stay on disk. "Remove Rejected Photos…" in the "…" menu does the same for all rejects in view.

## 6. Importing

- Add or drop files **or folders** (searched through subfolders). A dropped folder is currently treated as an add-on pack; now RAWs in it are
  added as photos and add-ons are installed.
- Photos appear at once with name and capture details. The "Generate previews?" dialog goes away; previews build in the background,
  visible cells first, with progress and cancel in the toolbar.
- Files already in the catalog are skipped and counted: "Added 280 photos, 20 were already here."
- Opening one file from Finder goes to the Darkroom. Opening several goes to the Light Table, on Last Import.
- Unreadable files stay in the grid with an error badge.

## 7. Batch looks

- Applying a film or recipe follows the Darkroom's rules: a film changes only the film (and, while native
  stock balance is on, the Kelvin value that follows it), a recipe changes everything a recipe holds. Each photo keeps its own grain seed on paste, as today.
- The rules must be one pure function on `CatalogFrameEdit`, tested against the Darkroom. Today they live in property observers on the
  open photo, which can't be used for 300 photos.
- **Fast thumbnails after a change.** Re-decoding each RAW would take minutes on a big selection. Instead, keep a 640 px linear copy of
  each photo on disk (about 1.8 MB each; `~/Library/Caches/Latent/`, 2 GB limit, oldest dropped first, safe to delete). A look change
  then costs a small read, about 4 ms of rendering and a JPEG write. Photos without a copy are decoded again.
- While a thumbnail is out of date the old one stays, with a small spinner.

## 8. Data

Catalog schema 2. All additions are optional, so schema 1 files load unchanged.

- `CatalogFrame`: `flag` (pick / reject), `rating` (1–5), `importID`, and `capture` (date, camera, lens, ISO, shutter, aperture, focal
  length). Existing frames get `capture` filled in the background; ImageIO returned the capture date for all 21 photos tried.
- `LatentCatalog`: `rolls`, each with id, name and frame ids.
- Schema 4 (2026-12-24) adds `comment` to `CatalogFrame`: its text and its author (user or agent).
- Schema 5 (2026-12-26) adds optional `agentMayEdit` and `agentEdit` (the user's `before`/`historyBefore` and the agent's `after` states, plus `date`) to `CatalogFrame`. Older catalogs show an update screen and are backed up before saving as version 5.
- Previews grow from 256 to 640 px on the long edge (27–97 KB each in testing). Old ones are shown until replaced.

**Risk: older builds.** The current app ignores the schema number and drops unknown fields when it saves, so running an old
`/Applications/Latent.app` once would erase flags, stars and rolls. Schema 2 therefore goes in a **new file, `catalog-v2.json`**; the old `catalog.json` is read once
and left alone. Edits made in an old build afterwards won't carry over. From now on the app refuses to overwrite a newer schema. Development
uses `LATENT_CATALOG_DIR`, never the real catalog.

## 9. Code

- `FilmSimCore/LibraryQuery.swift`: source, filters, sort, day groups. Pure, unit-tested.
- `FilmSimCore/FrameEditActions.swift`: apply film / recipe / exposure / paste to an edit. Pure, unit-tested.
- `Sources/Latent/LibraryModel.swift` (`@MainActor @Observable`): tab, source, filters, selection, focus, undo list. New file:
  `DarkroomViewModel` is already 2,866 lines and keeps the frames and the editor.
- `Sources/Latent/ThumbnailStore.swift`: loads from disk, limited memory, queue with visible cells first.
- `Sources/Latent/Views/LightTable/`: grid, cell, loupe, filter row, sidebar, inspector.
- **The grid is an `NSCollectionView`** wrapped for SwiftUI, as the sliders and photo canvas already are. It provides rectangle selection,
  keyboard movement, dragging and cell reuse, which SwiftUI's `LazyVGrid` leaves to us. ⇧-click (range from the focused photo) and ⌘-click
  (add or remove one) are our own: its ⇧-click only adds the clicked photo.
- Keep: no Xcode dependency, no `@State`, RAW decodes one at a time. An opened photo goes ahead of queued previews.

## 10. Phases

Each phase leaves a working app, with `swift test` green and screenshots.

| Phase | Contents | Check |
|---|---|---|
| **L0 Foundations** | Schema 2, capture details, background saving and bookmarks, `LibraryQuery` | Schema 1 catalog loads with every edit intact; 5,000-frame test catalog reaches a window in under 1 s |
| **L1 Grid** | Tabs, grid, thumbnails, size, sort, day groups, selection, shared Darkroom list | 5,000 frames scroll at 60 fps; clicking in the grid never decodes for the editor; Darkroom unchanged |
| **L2 Culling** | Flags, stars, filters, loupe, side by side, undo | Cull 100 photos by keyboard only; next photo appears within 100 ms when its proxy is cached |
| **L3 Catalog** | Folder import, Last Import, folders, rolls, missing files, removal | Import 300 RAWs and keep working; checksums of the photo files unchanged |
| **L4 Batch looks** | Film strip and inspector on a selection, paste, 640 px copies | Film on 100 photos: thumbnails done in under 10 s, one ⌘Z restores all; result equals doing it in the Darkroom |
| **L5 Finish** | VoiceOver, contrast over bright photos, README | |

L1 is the riskiest for the interface, so review it in the real app before L2.

## 11. Not in this version

Cropping, batch export, colour labels, keywords, smart rolls, stacking, a second window, watched folders, writing to
Lightroom or XMP, several catalogs, deleting files from disk. Cells draw whatever shape the thumbnail has, so crops will show up in the grid without layout
changes, and an export tab can take the grid's selection as its input.

## 12. Outcome (2026-12-21)

L0–L5 are built. Decided with the user: the tab names, double-click opens the Darkroom, and Lightroom flags and ratings are imported.

**Lightroom import.** Lightroom Classic keeps flags only in its `.lrcat` catalog, so `LightroomCatalog.swift` finds catalogs through Spotlight
and reads flags and stars by file path (SQLite, read-only). While Lightroom is open, its latest changes are only in `<catalog>-wal`, so
Latent then copies both files to a temporary folder, reads the copy and deletes it. Within an APFS volume the copy is instant and takes no
space; from another volume the whole catalog is copied, if there is room. Lightroom's own files are never locked or written. A photo in several
catalogs takes the most recently changed one. XMP (embedded or sidecar) is used where no catalog has marks. When added photos have any, one dialog
offers to import them and to build previews, with "Remember my choice"; Settings has Ask / Always / Never. Marks only fill in where Latent has
none. "Read Lightroom Flags and Ratings" does the same for photos already added.

**Measured** (M4, release build):

| | Result |
|---|---|
| 5,000-frame catalog | opens with about 1.5 s of CPU time, 234 MB of memory |
| Scrolling it | 60 fps at 1,200 pt/s; at 2,700 pt/s about 1 frame in 10 is late |
| Previews for 80 new iPhone DNGs on a network share | 42 s |
| One film on 80 photos | applied in 2 ms, thumbnails done in 3.4 s |
| Next photo in the loupe | already rendered (0 ms) once the neighbours had loaded |

**Differences from the text above**
- Preview progress is in the filter row, not the toolbar. Waiting thumbnails show an hourglass, not a spinner.
- Flags and stars also work in the Darkroom, on the open photo.
- Thumbnails, 640 px copies and loupe pictures belong to one version of the photo's file (size and modification date). When a disk is connected or
  removed every photo is looked for again. When Latent comes to the front it compares the files' dates and sizes (18 ms for 5,000 photos on the
  internal disk) and renews what is out of date. Thumbnails of older versions, which don't say what file they show, are kept unless the photo is newer.
- Locating one missing photo also relinks others from the same old folder that are next to it.
- TIFFs inside an added folder are skipped (usually exports); they can still be added directly.
- The minimum window width is 1180 (was 1120). Below 1420 the tabs are icons, and below 1290 the Darkroom's toolbar also gives up the zoom slider with − and +, so Develop stays visible.
- Return in the search field keeps the search, Escape clears it.

**Not tested:** Increase Contrast, VoiceOver by ear (labels were checked in the accessibility tree), the right-click menu, and XMP flags written
by Lightroom itself (only hand-made files).
