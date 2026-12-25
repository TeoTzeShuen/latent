# Stock window: Spec

Status: implemented 2026-12-24 (outcome in §8). The decisions in §2 are the user's; §6 lists what was assumed.

## 1. Goal

A small window, opened from the menu bar, to choose which films the app offers and which one photos without a film get. No film file is
deleted, moved or changed.

Done when you can cut a strip of 51 films down to 10 in the window, restart and still have those 10; when photos that use one of the other
films look and export exactly as before; and when a new default film shows up on every photo without a film.

## 2. Decisions (user, 2026-12-24)

1. **Films only.** Papers, LUTs and recipes are not in the window.
2. **A separate window**, opened with Stock > Manage Stocks…. No button in the main window.
3. **A disabled film is gone wherever a film is picked:** the strip in both tabs, the film menu at the top of the Darkroom's inspector, and
   the agents' `list_films`.
4. **It stays in the strip while in use:** if the open or selected photo has a disabled film, the strip shows that film for this photo.
5. **Stock menu:** Manage Stocks…, then Import Add-on…, Open Add-ons Folder and Reload Add-ons, moved from the File menu with their shortcut.
6. **Layout:** one compact list, grouped like the strip. The first build looked like a generic settings list, so the look was redone from a mockup (§3).
7. **The default film can't be disabled.** Making a disabled film the default enables it.
8. **Changing the default doesn't ask.** The window says how many photos it affects.
9. **Extras:** how many photos use each film, and a mark on films that are slow to develop. Show in Finder.
10. **No deleting a film from the strip:** "Remove User Stock" leaves the strip's right-click menu.

## 3. The window

```
+ (o)(o)(o)  Stocks                      ( Search films ) +
|            10 of 51 films on                            |
| +-----------------------------------------------------+ |
| | Default Film                                        | |
| | [# Liminal 640T (Vision3 500T)          ISO 640  ^v]| |
| | Used for the 91 photos without a film               | |
| +-----------------------------------------------------+ |
| |#Black & White############################## 3 of 12#| |
| | Kodak Tri-X 400 (Starter)            2 photos  (on) | |
| | Kodak Tri-X 400                                (off)| |
| +-----------------------------------------------------+ |
| |#Color Negative############################# 5 of 22#| |
| | Liminal 640T               Default · 7 photos  (on) | |
| | Kodak Portra 400 [Slow]                        (off)| |
| ...                                                     |
+---------------------------------------------------------+
```

- **Toolbar** like the main window's: title, "10 of 51 films on" as the subtitle, search in a capsule.
- **Default Film card:** the inspector's film menu with all installed films by group, and a small square in the group's colour instead of its tag. Below it, how many photos
  without a film get it. Choosing a film takes effect at once.
- **One card per group,** in the strip's order. Its title bar is filled with the group's colour, dark text on it; Black & White is a light grey instead of the strip's white.
  No BW, CN, CINE or E-6 here. The title bar of the group being scrolled stays at the top.
- **Rows:** name, red "RJ" badge for remjet-removed films, "Slow" tag, then "Default" and the number of photos that have this film of their own, then the inspector's small amber switch. A film that is off has its name, badge and "Slow" tag dimmed.
- **Switch:** takes effect at once; there is no OK button. The default film's is on and greyed out, with a tooltip that says why.
- **Slow:** a small rounded box in a soft red after the name, on films with more than 100 crystals per µm² over all layers (16 of 51 today). A long name is cut before the tag.
  Tooltip: "Slow to develop". No seconds, because they depend on the Mac and the photo.
- **Right click:** Make Default, Show in Finder (not for the built-in film). No Remove.
- ISO and colour balance are in a row's tooltip.
- **Search** filters by name (with "remjet", "removed" and "RJ" also matching remjet-removed films), or by the first paragraph of the description if no name matches; the counts stay those of all films.
- Resizable. It doesn't open by itself at launch, and closes with the main window, so that Latent still quits then.
- While an agent works the window is locked, with the same sentence as Settings.

## 4. Behaviour

**Disabled films**
- Saved as the IDs of the films that are off, in the app's preferences like the collapsed strip groups. Films it doesn't know are on.
- The photo's look, its previews and its exports don't change. Neither do film names in the grid, the inspector and the Light Table's filter.
- Recipes that use a disabled film stay and work.
- *In use* means: the film the photo had when it was opened, and the one it has now. So after trying other films you can still click back; when
  another photo is opened, the disabled film goes. On the Light Table the same holds for the selection, if all its photos have the same film.
- A group with nothing left to show disappears from the strip.
- Agents get the enabled films only, whatever is selected; another film's ID is refused as if it weren't installed.
- Importing a film that wasn't installed turns it on, also if it was off before it was removed. Importing it again over itself, or a whole
  pack, leaves the switches of installed films alone.

**Default film**
- Only the film: all other settings of a photo without a film stay the standard ones.
- It applies to every photo without a film, old and new, to Reset Settings, and to the photo that is open if it has none. Their previews are
  rebuilt in the background.
- "Without a film" means never edited, as in the Export tab. A photo where only the exposure was changed has kept the film it had then.
- A running batch keeps the film it started with. The change isn't an undo step.
- If the default film is removed, Liminal 640T takes its place until it is installed again.
- The command line tool keeps its own default.

## 5. Building it

| Step | Change | Check |
|---|---|---|
| 1 | `DarkroomViewModel`: disabled IDs and the default ID, stored in the defaults that tests can replace. One property for the default film instead of the fixed `liminal_640t` in `init` and `defaultFrameEdit()` | Tests: survives a restart; default can't be disabled; removed default falls back; open photo follows |
| 2 | Changing the default: refresh the open photo if it has no edit, request previews | Test: only photos without an edit get a new preview key; a running batch is unchanged |
| 3 | `filmStripItems` = enabled + in use; a list of enabled films for the inspector menu and the agents | Tests: strip in both tabs, click back, next photo; agents don't see the film in use |
| 4 | Import rule for new films | Tests: new film, same film again, pack |
| 5 | `Views/StockWindow.swift`, a `Window` scene, `StockCommands`; three items leave `FileCommands` | `everyMenuCommandIsDisabled` also covers Stock; window locked while an agent works |
| 6 | `FilmStrip.swift`: "Remove User Stock" leaves the right-click menu | Only Export as Template and Reveal in Finder are left for a film |
| 7 | README: the menu path of Import Add-on, two sentences on the window | |

Then the whole suite, and a run in the test app (never on the user's catalog or preferences). To try there in particular:
- Typing `m`, `\` and `p` in the search field, and pressing them without it: nothing may happen in the main window.
- ⌘Z with the Stock window in front must not undo a photo edit out of sight.
- Closing the main window with the Stock window open quits Latent.

## 6. Assumed, not asked

- The add-on items in the toolbar's and the inspector's "…" menus stay. "Save Darkroom Recipe…" stays in the File menu.
- "Remove User Stock" stays in the "…" menu of the Darkroom's inspector, now the only place in the app that deletes a film's file.
- "Delete Recipe" stays in the strip: nothing else in the app can remove a recipe.
- The switches are per Mac; they don't travel with the add-ons folder.
- An imported film isn't made the default.

## 7. Not in this version

Papers, LUTs and recipes; turning a whole group on or off; disabling from the strip; renaming; removing several films; pointing out the same
film from two packs; a default recipe or default settings. (The inspector panel is specified in `stock-inspector.md`.)

## 8. Outcome

- `StockSettings.swift` has the rules, `Views/StockWindow.swift` the window. The film menu, card, tag and switch are shared with the Darkroom's inspector (`InspectorSection.swift`).
- A new default cancels a running Develop of an open photo without a film, as any film change does.
- Undoing a photo's first edit leaves it with the film it had then, so it no longer counts as "without a film".
- Films copied into the add-ons folder by hand keep their old switch; only Import turns a new film on.
- Keys: arrows select, Space switches, ⌘↩ makes the selected film the default, ⌘F goes to the search. Undo and the menu's plain keys do nothing in this window.
- The window closes one turn after the main one: SwiftUI closes and shows the main window again when a file is opened from the Finder.
- At least 420 points wide when the inspector is hidden (800 when shown); below that the search leaves the toolbar.
- With 2000 photos and 51 films (median): opens in 72 ms, a switch takes 36 ms.
- Known: after an agent's session, search text typed before it stays slightly dimmed until the next key. Not checked: VoiceOver by ear, macOS 26.
