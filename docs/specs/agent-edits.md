# Agent edits: permission per photo, undo, and the catalog update screen

Status: **implemented 2026-12-26.** Changes the rules in `agent-access.md`, section "What an agent may change".

## 1. Why

Today an agent may give a film only to a photo that was never edited. Any film, and even Reset Settings, closes the photo to agents for good, and nothing in the app opens it again. The app guesses from the photo's state whether the user would mind. From now on the user says so.

The flow: turn agents on once in Settings. Select photos on the Light Table and allow agent edits. Let the agent run. When its session ends, the photos are closed again. Whatever it did can be taken back per photo, also after a restart.

Three parts: **A** permission, **B** undo, **C** catalog version 5 with an update screen. A and B need C.

## 2. In the app

### The MCP card

In the Light Table's inspector, between Look and Info:

```
MCP
Allow agent edits                      [switch]
Last agent edit        26 Dec · film, flag, comment
[            Undo Agent Edits             ]
```

- The switch acts on the whole selection. If the photos differ it shows the mixed state, and a click allows all of them.
- "Last agent edit" and the button are there only if a selected photo has agent edits that can be undone. With several photos the row says "12 of 35 photos".
- The card is hidden while agents are off in Settings, unless there is something to undo. Then it has no switch.

### Elsewhere on the Light Table

- **Right-click menu and Photo menu:** "Allow Agent Edits" (with a tick) and "Undo Agent Edits".
- **Key:** `A` switches the permission for the selection. It is free today. Light Table only.
- **Badge:** an allowed photo has a small badge on its thumbnail, clear of the flag and the missing-file badge. VoiceOver says "agent can edit".
- **Filter row:** an "Agent" menu with Any, "Agent can edit" and "Edited by agent". It is hidden under the same rule as the card, applied to the whole catalog.
- Allowing and closing are undo steps in the Light Table, like flags.

## 3. Part A: permission

### Rules

- An agent may change **only allowed photos**. It can still see every photo, to compare similar frames.
- This replaces "only where the photo has none" and "never edited". An empty flag on a photo that isn't allowed is refused too. To have a whole shoot culled: ⌘A, `A`.
- On an allowed photo it may replace flag, stars, film, recipe and exposure, whoever set them.
- **It never changes a comment of the user's.** It may replace an agent's comment, also one from an earlier session.
- A pick or reject still needs a comment. The exception is a photo with a comment of the user's: the flag is set, and the answer asks the agent to give its reason in its final message.
- Crop, highlight mode and the other settings stay out of its reach.

### When permission ends

- The end of a session closes **all** allowed photos, not only the changed ones, however it ends: finished, Stop, disconnected, idle, agents turned off, quitting. The app does this. The agent is neither asked nor able to prevent it.
- One exception: a session that changed nothing leaves them open, so a client that crashes on its first call costs nothing.
- The message at the end gets a button: "The agent changed 35 photos. **Allow Again**". It stays until it is used, dismissed or replaced by another message. It opens the same photos that were open before, for another round. When the message is gone, the session's roll does the same job: open it, ⌘A, `A`.
- Otherwise permission stays until the user closes it, also after a restart. If Latent crashes during a session, the photos are still open at the next launch.
- A photo that is removed and added again gets its permission back with its look and flag.

### `apply_film` builds on the photo

Today it starts from the default settings, which would throw away the user's crop and white balance on an edited photo. New:

| Call | Result |
|---|---|
| film | The photo's look **as it was when the session started**, with this film. Same as a click in the film strip, so crop, white balance and exposure stay |
| recipe | The same, with this recipe. It replaces every setting it holds, as a click does; crop, decode and highlight mode stay |
| film or recipe, and exposure | As above, with this exposure |
| exposure without film (new) | The look the photo has now, with this exposure |
| film `null` | The look and history from the start of the session |

A second choice in one session therefore has nothing left of the first. `compare_films` renders on the same base, so that it shows what `apply_film` would give.

### Tools

- `start_session` with no allowed photo is refused and doesn't lock the window: "No photo is open to agents. Ask the user to select photos in the Light Table and turn on “Allow agent edits”." Otherwise its answer counts the allowed photos.
- `list_photos`: each allowed photo has `"editable": true`; new filter `editable_only`. `unedited_only` stays, but no longer means "can get a film", so its description changes.
- The refusal reads: "not open to agents; the user can allow it in the Light Table".
- No tool can grant permission.
- Update the tool descriptions and the server's instructions, which still explain the old rules.

## 4. Part B: undo

### What it goes back to

**The photo as the user last left it.** Not one session back: after "warmer" and "a bit less", one click returns to the user's own version, not to the first round.

- Before an agent's first change to a photo, the app keeps the photo's flag, stars, comment, look and history.
- A later session keeps that copy, for each kind by itself (flag, stars, comment, look), if it is still as the agent left it. What the user has changed since is the new copy of that kind. So changing only the stars after the first round doesn't make the agent's film the user's.

### What it does

Each kind is handled by itself, so that the user's later work isn't lost:

| Kind | Still as the agent left it | Changed since |
|---|---|---|
| Flag, stars, comment | Back to the copy | Stays |
| Film and settings | Look and history back to the copy. A photo without an edit has none again | The copy's look, as a new history step "Undo Agent Edits". The newer look stays in the history |

- It works on the selection, as one Light Table step, so ⌘Z brings the agent's version back, and with it the possibility to undo it again.
- It says what it did: "Undid agent edits · 34 photos. 2 kept a newer flag, stars or comment."
- Afterwards the copy is gone. Permission and rolls don't change.
- Not possible while an agent works.
- A photo counts as "edited by agent" while undo would change something. If the user has already taken it all back with ⌘Z, it doesn't.
- Photos an agent edited before this version have no copy and can't be undone this way. Their history steps ("Agent: …") are still there.

## 5. Part C: catalog version 5

### Data

Two optional fields in `CatalogFrame`, absent when there is nothing to say:

```swift
/// Agents may change this photo. nil = no.
public var agentMayEdit: Bool?
/// The user's version and the agent's, while there are agent edits to undo.
public var agentEdit: AgentEdit?

public struct AgentEdit: Codable, Sendable, Equatable {
    public struct State: Codable, Sendable, Equatable {
        public var flag: PhotoFlag?
        public var rating: Int?
        public var comment: PhotoComment?
        public var edit: CatalogFrameEdit?
    }
    /// As the user left it.
    public var before: State
    public var historyBefore: EditHistory?
    /// As the agent left it, to tell the user's later changes apart.
    public var after: State
    public var date: Date
}
```

- `agentEdit` is written with each of the agent's changes, not at the end of the session, so a crash loses nothing.
- Damaged-catalog reading (`SalvagedFrame`) and validation cover both fields. A copy with invalid settings is dropped with a warning; the photo itself stays.
- The number goes to 5 because version 4 builds would silently drop the fields. They open a version 5 catalog read-only, as 1.0.0 already does with any newer one.
- The history is stored twice for photos with agent edits. Measure the file with 1000 such photos and 10 steps each before accepting this.

### The update screen

Shown in the main window instead of the app when the catalog on disk is from an older version. This includes the first catalog format (`catalog.json`).

```
                     [app icon]

              Update your catalog

  This version of Latent needs to update your catalog
  (1,204 photos). Your photo files are not touched.

  Afterwards, older versions of Latent can open the
  catalog but can't save changes to it. A copy of the
  current catalog is kept in the catalog folder.

        [ Close Latent ]   [ Update Catalog ]
```

- **Update Catalog** (Return): 1. copy the file byte for byte to `catalog-v4-20261226-153000.json`; 2. load it as today; 3. save it as version 5 at once; 4. open the app. An identical copy from an earlier attempt is used again. Latent never deletes these copies.
- **Close Latent** (Escape), the window's close button and ⌘Q quit. Nothing in the catalog folder has changed.
- **If the copy or the save fails** the screen stays, says why, and offers the same two buttons. The old catalog is still in place, because saving replaces the file only when it is complete.
- **No screen:** on a first run, when the catalog is current or from a newer version, when it can't be read at all, or when another copy of Latent has it open. Those cases go on as today; the last one is read-only and updates nothing.
- **If the main file is damaged** the backup's version decides. The existing recovery then runs after the click.
- It comes once per Mac, because each Mac has its own catalog.

### While the screen is up

`restoreCatalog()` runs inside the model's `init` today. It is split: reserve the catalog and look at its version first, then load now or after the click.

- `load()` writes the backup file and may move a damaged one, so it must not run before the click.
- Nothing may be saved: the model counts as locked and read-only, which also disables the menus.
- `DarkroomRootView` isn't built, so keys, the agent socket and the quit handlers aren't installed yet. Files opened from Finder wait in the app delegate and are imported after the update.

## 6. Building it

| Step | Change | Check |
|---|---|---|
| 1 | `Catalog.swift`: version 5, the two fields, salvage, validation | Tests: round trip; version 1 to 4 files load; an invalid copy is dropped alone; file size |
| 2 | `CatalogStore`: "needs an update" without changing anything; copy, load, save | Tests: folder is byte-identical after the check; copy equals the original; failed copy and failed save leave the old file |
| 3 | Split `restoreCatalog()`; `Views/CatalogUpdateView.swift`; switch in `LatentApp` | Tests: nothing saved before the click, also on quit; menus disabled; Finder files arrive afterwards; no screen in the cases above |
| 4 | Permission in `RollFrame` and `LibraryModel`, card, menus, key, badge, filter | Tests: mixed selection; undo; restart; removed and added again |
| 5 | `AgentAccess+Changes.swift`: new rules; closing at the end; Allow Again | Tests: every kind on allowed and other photos; the user's comment; every way a session can end; a session without changes |
| 6 | `apply_film` and `compare_films` on the photo's own look; exposure alone | Tests: crop and white balance survive; second choice; `null`; the comparison equals the result |
| 7 | Keeping the copy, Undo Agent Edits | Tests: each cell of the table in section 4; two rounds, then undo; the user's change between rounds; ⌘Z; restart |
| 8 | Tool descriptions, server instructions, `agent-access.md`, `light-table-grid.md`, README ("AI Agents"), catalog version in `HANDOFF.md` | |

Tests that change on purpose: `aPhotoEditedBeforeKeepsItsLook` and its neighbours in `AgentChangesTests` test the old rules. Tests with a fixed version number (4, or 5 as "newer") and app tests that start with an old catalog need adjusting.

Then the whole suite, renders byte-identical, and a run in the test app with a **copy** of a version 4 catalog, never the user's own. To try there: both buttons of the update screen; a real agent session on edited photos, then Allow Again, a second round, a restart, and Undo Agent Edits.

## 7. Decided and assumed

- Decided by the user: undo goes back to the user's last version, not one session back. A session that changed nothing leaves its photos open.

Assumed, not asked:
- The card is called "MCP" as asked. Everything else keeps saying "agent", like Settings, the rolls and the comment card.
- A flag without a written reason is fine on an allowed photo that has the user's comment.
- Reset Settings stays as it is. It no longer matters to agents.

## 8. Not in this version

An agent asking for permission; permission by kind (only flags, only films); undoing a single session; the card in the Darkroom; going back to an older catalog version from inside the app (quit, and rename the copy to `catalog-v2.json`).

## Outcome

Parts A (per-photo permission), B (Undo Agent Edits), and C (catalog schema 5 with update screen) are implemented.
- Closing all allowed photos after a changed session strips prior `.agentPermission` undo/redo entries and clears `agentMayEdit` in `.removal` undo copies so ⌘Z/⇧⌘Z cannot reopen photos.
- The MCP card renders a `Mixed` label beside the switch when selections differ (SwiftUI's switch style has no native mixed state); toggling it allows all selected photos.
- `apply_film` (now with optional `film`) and `compare_films` share the session-start base; exposure alone builds on the current look; `film: null` restores the start look and history.
- Tool descriptions, server instructions, `agent-access.md`, `light-table-grid.md`, and `README.md` (`AI Agents`) are updated.
