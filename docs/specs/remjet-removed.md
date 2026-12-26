# Remjet-removed films and their badge: Spec

Status: decisions made 2026-12-25; steps A, B and C1 built and tested, C2 decided, C3 written 2026-12-26. Extends `stock-window.md` and `stock-inspector.md`.

## 1. Goal

Cinema film with its remjet removed looks different: bright lights get a red-orange glow. Latent has one such film, Liminal 640T, and
nothing in the film strip says what is special about it.

- **A. Marking:** the film file says that the remjet was removed.
- **B. Badge:** a red "RJ" with a slash, in the film strip and, prominently, in the Stock window.
- **C. Films:** a pack of five more, made from the cinema films Latent already has.

Done when you can pick out every remjet-removed film in the strip without reading its name, when the Stock window marks them clearly,
and when there is a choice of them in daylight and tungsten, muted and vivid.

A and B work with Liminal 640T alone, so they don't wait for C.

## 2. Decisions (user, 2026-12-25)

1. More remjet-removed films.
2. A badge in the film strip: a red squircle, "RJ" with a slash.
3. The badge in the Stock window too, prominently.
4. Eight films, called "Liminal …" like the first one; five of them stay (decision 8).
5. They belong to Cinema (CINE). Liminal 640T moves there from Color Negative (CN), so its tag on the Light Table changes too.
6. Liminal 640T is renamed from "Liminal 640T (Remjet-Free Tungsten)" to "Liminal 640T (Vision3 500T)": like the new films, the brackets say what it is made from. Its ID stays.
7. No explanation of what a removed remjet does, in the card or the tooltips: whoever uses these films knows (2026-12-26, after seeing it).
8. After the contact sheets (2026-12-26), five films stay: 64D, 250D, 125T, 160T and 640V. Dropped: 320D and 250T, near-duplicates of 64D and 640T, and 400T, which sits between 125T and the Vision3 films.
9. The daylight films, 64D and 250D, get a calmer glow than the tungsten films (§5). With the tungsten values, hard backlight at +3 EV turned yellow.

## 3. A: Marking

A new optional field in the film file: `"remjetRemoved": true`. Without it, the film is not marked.

- **Never guessed from the halation.** Aerocolor IV halates strongly too (0.14 in red), but it never had remjet.
- `hasRemjet` keeps its meaning: remjet is on the film now. A file with both set to true is refused, with a message. A marked file without `hasRemjet` has no remjet, however low its halation.
- Liminal 640T gets `remjetRemoved: true` and `hasRemjet: false`. `schemaVersion` stays: older versions of Latent ignore the field.
- A template exported from a marked film keeps the field. Templates exported from Liminal 640T earlier have no badge until it is added.

**What follows from it**
- **Group:** `StockGroup` is Cinema for a color negative with `hasRemjet` or `remjetRemoved`.
- **3D microscope:** the label and the "Backing" row say "Remjet Removed" for marked films only. Today they go by the red halation times the
  Halation slider, so Aerocolor IV is called "Remjet removed", and Liminal 640T isn't at a low setting (`REVIEW.md`, A5-6). For the others:
  above 0.12 in the film file, without the slider, "No Anti-Halation Layer"; otherwise as today ("Anti-Halation Backing", in the row "Anti-halation dye").
  The backing's slab follows the same rule as its label: see-through for the first two, solid otherwise.
- **Agents:** `list_films` gets `"remjet_removed": true` for marked films, and nothing for the others.

## 4. B: Badge

One view, `RemjetBadge(height:)`, in all places, so that it is learned once.

```
 .--------.
 | R J  / |    red squircle, white bold "RJ",
 |   /    |    white slash from bottom left to top right
 '--------'
```

- **Shape:** rounded rectangle with continuous corners, 1.25 times as wide as high, corner radius 0.3 of the height.
- **Colour:** red (0.86, 0.15, 0.13), white letters (contrast about 4.8:1). A thin dark outline separates it from red photos.
- **Slash:** white, with a thin red edge on both sides, so that the letters stay readable under it.
- **No other meaning is red like this:** "Slow" is a pale salmon tag with black text, the amber outline marks the film in use.
- **Letters:** centred by their outline, not as text, whose margins push them to the left.
- **Tooltip:** "Remjet removed". VoiceOver reads "remjet removed" after the film's name.

**Film strip**
- 16 points high, in the top right corner of the thumbnail, 5 points from the edges, so it clears the amber outline. The name stays at the bottom.
- It is needed there: the glow's ring has a radius of 0.23 mm on a 36 mm wide frame, about half a point on a 92-point thumbnail.
- Always shown, whatever the photo or the Halation slider: it describes the film, not the photo.
- A recipe has the badge when its film has it. A collapsed group shows none.
- The thumbnail's tooltip gets the badge's as a second line.

**Stock window**

```
| #Cinema                  6 of 24#| Liminal 250D               (on) |
|  Kodak Vision3 250D 5207    (on) | +-----------------------------+ |
|  Kodak Vision3 50D 5203     (  ) | | [RJ/]  Remjet Removed       | |
| >Liminal 250D  [RJ/]        (on) | +-----------------------------+ |
|  Liminal 125T  [RJ/] [Slow] (on) | [ photo in this film          ] |
|  ...                             |                                 |
```

- **List:** the badge 15 points high, right after the name and before "Slow". Dimmed like "Slow" when the film is off.
- **Panel:** a card of its own between the name and the photo, filled with the badge's red at 22%: the badge 30 points high, "Remjet Removed" beside it in
  the title font. Only for marked films; for others the photo stays where it is.
- **Facts:** "Remjet" says "Removed", "Yes" or "No".
- **Search:** "remjet" and "RJ" find all marked films, as if the words were part of their names.

## 5. C: Films

A fifth generated pack, `RemjetRemovedPack` ("Remjet-Removed Cinema Pack"), key `remjet-removed` in `scripts/generate_packs.py`.

| New film | ID | Made from | Why this one |
|---|---|---|---|
| Liminal 64D (Vision3 50D) | `liminal_64d` | `kodak_vision3_50d_5203` | Finest daylight film |
| Liminal 250D (Verita 200D) | `liminal_250d` | `kodak_verita_200d_5206` | Deep blacks, rich colour, cool shadows |
| Liminal 125T (EXR 100T) | `liminal_125t` | `kodak_exr_100t_5248` | Very muted, lifted shadows |
| Liminal 160T (5247 II Alt) | `liminal_160t` | `kodak_5247_ii_alt` | Very vivid |
| Liminal 640V (Eterna 500 Vivid) | `liminal_640v` | `fuji_eterna_500_vivid` | Soft highlights, magenta shadows |

- **Left out:** Vision3 500T, because Liminal 640T is made from it. Eterna 500 and EXR 200T 5293 are close to films in the table. Kodak 5247 (1950),
  5247 II, 5248 and 5250 look so faded that the glow would hardly be the point.
- **Names:** never "CineStill" or "800T". CineStill claims "800T" as a trademark and has acted against other film sellers over it. The name in brackets says what the film is made from.

**What changes against the source film**, the same for all five except the glow. The tungsten values are Liminal 640T's:

| Field | New value |
|---|---|
| `remjetRemoved`, `hasRemjet` | true, false |
| `optics.halationStrength` | Tungsten [0.36, 0.065, 0.005], daylight [0.24, 0.035, 0.003], instead of [0.02, 0.005, 0] |
| `optics.halationBounceDecay` | Tungsten 0.5, daylight 0.45, instead of 0.4 |
| `hdLogE`, `midGrayLogE` | minus 0.11: a third of a stop faster |
| `iso` | the next third of a stop, as in the table |
| `hdDensity` | density above the lowest knot times 1.15 (red) and 1.12 (green, blue): more contrast, standing in for C-41 instead of ECN-2 |
| `id`, `name`, `author`, `description` | new |

Everything else stays the source film's: sensitivity, base, dyes, sharpness, couplers and grain settings. Liminal 640T itself has softer optics and
coarser grain than its source; that is its own character and isn't copied. Its look doesn't change.

**These are estimates, and the files say so.** No measured data of a remjet-removed film was found (search of 2026-12-25). The source notes read:
"An invented film: Kodak Vision3 50D 5203 without its remjet. Halation, speed and contrast are Latent's estimates. Adapted from spectral_film_lut (MIT)." Where the source film's notes say that its dye curves are estimated, the new film's say so too.

**What to expect**
- The glow is the main difference. Even areas don't change with halation, by design (`METHODOLOGY.md`).
- With the scanner readout the extra contrast will hardly show: all negatives lie between 14.9 and 15.9 L* per stop there. It shows on print paper.
- So a new film differs from its source mostly at bright lights and hard edges, and from the other new films as much as the sources differ.
  A film that doesn't earn its place at step C2 is dropped.

**Descriptions** follow `stock-inspector.md` §4: measured, at most 200 characters, in `scripts/stock_descriptions.json`, approved by the user.
The licence files are written as for the other packs.

## 6. Building it

| Step | Change | Check |
|---|---|---|
| A | Field, validation, Liminal 640T, group, microscope labels, `list_films` | Tests: marked, unmarked, contradictory file; Aerocolor IV isn't marked; Liminal 640T is in Cinema; labels don't change with the Halation slider; an exported template keeps the field. Renders byte-identical |
| B1 | Badge and film strip | Tests: which items have it, recipes too. Screenshots over a bright, a dark and a red photo, selected and not, on both tabs |
| B2 | Stock window: list, panel, facts, search | Tests for the facts and the search ("remjet", "RJ", "portra" as before). Screenshots at 420 and 820 points, long name with "Slow", film off, locked |
| C1 | Pack in the script | Test: against the source only the fields in §5 differ. The script's own limits pass. `filmsim-cli stocks` lists all without a warning. An 18% grey stays neutral on print paper |
| C2 | Contact sheet: each film next to its source, on a night street, a backlit daylight photo and a portrait, scanner and print | **Stops for the user:** which films stay, and whether the glow is right in daylight |
| C3 | Descriptions, README (number of profiles and packs, the badge), `METHODOLOGY.md` if it names the only film | **Stops for the user's approval of the texts** |

For all: the full test suite passes, and films that exist today render byte-identically.

After A, Liminal 640T sits in another group; its ID, and so every photo that uses it, is unaffected. After C the new pack has to be imported on every Mac, and belongs in the packs zip of the release.

## 7. Assumptions

- The same halation for all films of one light balance. In reality it depends on the film and on how much light its layers let through, but there is nothing to measure it from.
- The generated Vision3 films stay marked as having remjet. Kodak now makes them with an undercoat (AHU) instead, which it says holds back halation at least as well.
- The badge isn't a setting and can't be turned off.

## 8. Not included

- The badge on Light Table tiles and in the film menus.
- A switch that removes the remjet from any film. It would do away with the pack, but photos, recipes and agents choose a film by its ID, and a film with a switch is a second kind of choice everywhere.
- Comparing with the source film instead of the default film in the panel. Useful here; it needs a link from film to film.
- Data measured from real remjet-removed film; the undercoat (AHU) as a third kind of backing.

## 9. Outcome of C (2026-12-26)

- `RemjetRemovedPack` has five films, with texts approved by the user. The script now makes 69 profiles in five packs; the other four packs come out byte-identical.
- Glow around the clock in the night street photo, as red lift with the scanner readout, against Liminal 640T: 64D 0.64, 125T 0.68, 250D 0.74, 640V 1.04, 160T 1.18. 125T has the tungsten values; its muted colour makes the glow look calmer.
- Each film's colour differs from its source film's by about 0.1 ΔE00 on a chart: the glow is what sets them apart.
- 160T is called "(5247 II Alt)", not "(5247 II)", because Kodak 5247 II is a different, muted film in the cinema pack.
- `METHODOLOGY.md` needed no change: it names Liminal 640T only as the built-in one.
