# Stock inspector and film descriptions: Spec

Status: implemented 2026-12-25 (outcome in §8). Extends `stock-window.md`.

## 1. Goal

Make films easy to judge, for people pruning the strip and for agents choosing a film.

- **A. Inspector:** a panel in the Stock window that shows the selected film: a photo in it, its grain, a description and its data.
- **B. Descriptions:** every film gets a short text about how it looks *in Latent*. Today most descriptions only name the source.

Done when you can go through all films with the arrow keys and see for each what it does to your photo, how its grain looks and how it
differs from its nearest neighbour; and when an agent gets the same description from `list_films`.

A works with today's descriptions, so it doesn't wait for B.

## 2. Decisions (user, 2026-12-24 and 2026-12-25)

1. The panel is in the Stock window, right of the list, and shows a photo, the grain, the description and more details.
2. Layout as in the mockup (§3).
3. Descriptions are for pruning and for agents.

## 3. The panel

```
+ (o)(o)(o) Stocks  10 of 51 films on      ( Search films ) [|] +
| Default Film card           | Kodak Gold 200             (on) |
| #Black & White      3 of 12#| [ photo in this film          ] |
|  ...                        |   Hold to compare with Liminal  |
| #Color Negative     5 of 22#| [ grain 0.4 mm ][ struct. 0.1 ] |
|  Kodak Ektar 100 [Slow] (on)| Description                     |
| >Kodak Gold 200         (on)| Type, speed, balance, remjet,   |
|  Kodak Portra 160 [Slow](  )| used by                         |
|  ...                        | > Curves                        |
|                             | > Source                        |
+---------------------------------------------------------------+
```

- **List:** unchanged. The panel follows its selection. When the window opens, the default film is selected. If the search hides the
  selected film, the panel says "No film selected".
- **Name and switch:** the same switch as in the row, with the same rules (default film, lock).
- **Remjet removed card:** only for remjet-removed films, between the name and the photo, tinted with the badge's red at 22%: the 30-point badge and "Remjet Removed". Other films omit it so the photo stays put.
- **Photo:** 240 points high, cropped to fill, so that nothing below moves from film to film.
  - The photo the strip previews: the open one in the Darkroom, the focused one on the Light Table; in the Export tab the open one, if any.
    With no such photo, or one that can't be read, the synthetic chart.
  - It has the photo's own settings and crop; only the film is changed. No grain, as in all previews.
  - Pressing and holding shows the same photo in the default film. The hint below names that film, and is left out for the default film itself.
- **Grain:** two square patches, 0.4 mm ("Grain") and 0.1 mm ("Structure") of film, 400 pixels each.
  - An even mid grey (0.18), standard settings and a fixed seed, never the photo: so two films differ only by the film.
- **Description:** see §4. Without one, the card is left out.
- **Facts:** type; ISO; balance (not for black and white); remjet (not for black and white: "Removed", "Yes" or "No", using the 3D microscope's rule when the file doesn't say); number of photos.
- **Curves**, folded at first: density against exposure, and sensitivity from 380 to 780 nm. Red, green and blue; one line for black and white.
- **Source**, folded at first: the source notes, the author and the licence.
- **Show and hide:** a sidebar button at the right end of the toolbar; the choice is saved per Mac, shown at first. Hidden, the window is as narrow as today
  (440 points, at least 420). Shown, it is 820 points wide and the list keeps its width. The window stays on the screen.

**Speed.** A 0.4 mm or 0.1 mm patch took 0.18 to 0.22 s for the film with the most crystals, 9 ms for Tri-X (512 pixels, M4). So:
- Nothing renders until a film has been selected for about 0.15 s; a newer selection cancels what hasn't started.
- The photo comes first, then the two patches. The old pictures stay until the new ones are there, dimmed if that takes longer than 0.3 s.
- Patches are kept in memory per film until the add-ons are reloaded.
- With the panel hidden or the window closed, nothing is rendered for it.

## 4. Descriptions

**In the file:** still the `description` field, no format change. First paragraph: the look. After an empty line: the source notes.
A description without an empty line is shown whole.

**Text:** at most 200 characters, up to three short sentences: the look, what it suits, how it differs from its nearest neighbour. For example:
"Soft contrast, muted greens, slightly warm. For portraits and overcast light. Finer grain than Portra 800."
- About Latent's render, never the film's reputation. Each claim about contrast, saturation, colour or grain needs a measurement behind it.
- Films that come out nearly the same say so ("Nearly identical to …").
- Same words for the same thing in all films, with fixed limits for each word.

**Measured** for every film at standard settings: contrast on a grey scale, how highlights and shadows end, saturation, colour cast in shadows, mid tones and
highlights, the shift of the main colours and of skin patches on a colour chart, grain at 0.4 mm, and the colour difference to every other film of its kind.

**Where the texts live:** one JSON file next to `scripts/generate_packs.py`, by film ID, which the script reads. A film without a text keeps only its source
notes. The starter pack and Liminal 640T are edited directly.

**Where they are used:**
- The panel: first paragraph as the description, the rest under Source.
- `list_films`: the first paragraph only.
- The Stock window's search looks in the first paragraph when no film's name matches. Always looking there would find Gold for "Portra",
  because descriptions name other films.

The user reads and approves all texts before they go into the packs. Installed packs have to be imported again on every Mac; IDs, and so photos, are unaffected.

## 5. Building it

| Step | Change | Check |
|---|---|---|
| A1 | Rendering for the panel: photo with another film, grain patches from an even grey, cancelling, cache | Tests: only the film differs from the photo's settings; the patches don't depend on the photo; skipping through films renders only the last; the cache is emptied on reload |
| A2 | The panel, the toolbar button, the window's width | Tests for what is shown per film, for no photo, black and white, no description; screenshots with the panel shown and hidden, long names, black and white, a portrait photo |
| A3 | First paragraph for panel, agents and search | Tests: with and without an empty line; `list_films` has no source notes when there is a look |
| B1 | Measure all films, choose the words and their limits, draft the texts | A table with the numbers behind each text; **stops for the user's approval** |
| B2 | JSON file, script, regenerated packs, starter pack, Liminal | Only `description` differs in every film file; renders are byte-identical |

For both: the full test suite passes; nothing changes in the look of photos, previews or exports.

## 6. Assumptions

- "Standard settings" are those of a photo that was never edited, with the scanner readout.
- Selecting the default film when the window opens is new; until now nothing was selected.
- While an agent works, the panel can be read, but its switch is locked like the list's.
- The curves come straight from the film file, without push or pull.

## 7. Not included

Editing film values, several films side by side, papers, LUTs and recipes, the 3D cutaway in the panel, moving the grain patch, descriptions in the film strip.

## 8. Outcome

**A, the panel** (2026-12-25)
- `StockInspector.swift` (what is rendered and when), `Views/StockInspectorPanel.swift`, the window's width and button in `Views/StockWindow.swift`, and separate sessions in `RenderWorker`, so the Darkroom's own aren't touched.
- All 607 tests pass, 13 of them new. In the test app with 51 films, slider drags were as fast with the panel open as without; memory grew by 100 MB in the first pass through all films, then stayed flat.
- An edit on the Light Table reaches the panel once the photo's new preview is ready.
- The search field is shorter while the panel is hidden, so that it fits at 420 points. It is a toolbar item of its own in each state: resized in place, it overlapped the button on macOS 26.
- At least 800 points wide with the panel. Not checked: VoiceOver.

**B, the descriptions** (2026-12-25, texts approved by the user)
- `scripts/stock_descriptions.json` has the texts of the 46 generated films; the four starter films and Liminal 640T have theirs in the film file. The longest is 149 characters. Papers are unchanged.
- In the film files only `description` changed, and the name of four films: upstream's "Trix-X" is now "Tri-X". IDs are unchanged, "trix_x" included. Three films rendered with old and new files are byte-identical.
- No contrast words for negatives: with the scanner readout all of them lie between 14.9 and 15.9 L* per stop, too close to see.
- Blind check of the agents' last draft: a vision model picked the described film out of four look-alikes in 23 of 51 cases (13 by chance). The texts narrow a choice down; the pictures decide it.
- Identical: 5222 and 5222 Dev 6, Tri-X 400 and Tri-X 400 Dev 6. Several others are close to it, and their texts say so.
