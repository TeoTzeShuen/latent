# Agent access (MCP)

An AI agent makes the first pass over a shoot: it looks at the photos, picks and rejects, gives stars, writes the reason in each photo's comment and chooses a film. A person reviews afterwards.

## Shape

`MCP client <-stdio-> latent-mcp <-Unix socket-> Latent`

- **`latent-mcp`** (`Sources/latent-mcp`, `Sources/AgentLink`) is a small program in the app bundle. It speaks the Model Context Protocol, tools only: revision 2026-07-28 (stateless, `server/discover`) and the handshake revisions 2025-11-25, 2025-06-18 and 2025-03-26. It never starts Latent and changes nothing itself. No outside packages.
- **The app** does all the work (`Sources/Latent/Agent/`), because it holds the catalog in memory and rewrites the whole file.
- **The socket** is `agent.sock` in the catalog's folder, for the user only (mode 0600), and exists only while "Allow agents to use Latent" is on (Settings, off by default). One line of JSON per request and answer. `LATENT_CATALOG_DIR` applies to both sides.

## Session

`start_session` locks the window, `finish_session` unlocks it; all other tools need a session. Only one connection can have it.

- Refused during an export or its file check, a Develop, an open crop, an open dialog or sheet, while photos are being added, while the engine starts, and when the catalog can't be saved.
- Ends by `finish_session`, Stop, the client going away, 5 minutes without a call (a running call isn't idle), the setting being turned off, or quitting. However it ends, what was done stays, is saved, and is in a new roll "Agent · 24 Dec" ("(2)" for the next one that day). A change the agent took back doesn't count; without changes there is no roll.
- A call answers within 25 s. What takes longer goes on in the background. If the app's main thread is stuck behind a dialog, the call is refused after 10 s and never carried out.

## Lock

`AgentCover` lies over the main window, toolbar included, with what the agent is doing, how many photos it has marked, and Stop. `AgentLock` filters keys everywhere and the mouse in the other windows. All menu commands are disabled, and the model's own functions refuse (`isLocked`). What stays: Stop, quitting, hiding, minimising, full screen, moving and resizing. No key presses Stop. The main window can't be closed. Files opened from Finder or dropped are refused with a message on the cover.

## What an agent may change

Checked in `AgentAccess+Changes.swift`, not in the tool descriptions:

- flag, stars and comment, each only where the photo has none of that kind;
- film, recipe and exposure only on photos that were never edited (a crop, a reset or an undone edit counts as edited);
- what it set itself in the same session, which it can correct or take away.

A pick or reject needs a comment. On a photo with a comment of the user's the agent can't write its reason, so it can't flag it either; stars and film are still possible. A mistake in the arguments changes nothing at all; a refused photo doesn't stop the others, and the answer says per photo what was done and what was refused. Each call is one undo step in the Light Table, and a film is a step in the photo's history whose label starts with "Agent:".

## Tools

`start_session`, `finish_session`, `list_photos`, `get_previews` (up to 12 photos on a numbered sheet), `inspect_photo` (one photo, or a region from the half-size RAW decode), `list_films`, `compare_films` (up to 8 on one sheet), `set_marks`, `apply_film`. Their descriptions and arguments are in `AgentToolList.swift`.

- Photo IDs are the first 8 characters of the photo's UUID, the same in every session.
- Pictures are sRGB JPEGs of at most 1568 px, without grain. Lists give folder names, never paths.
- 12 photos without previews (42 MP Sony and 12 MP iPhone RAWs) took about 8 s on an M4; after 20 s a call returns with what is ready and names the rest.

## Limits

- Undo keeps 100 steps, so a session with more calls than that pushes out the user's older ones.
- Stop can only be pressed with the mouse or through accessibility.
- A call that the client cancels while it runs is still carried out; only its answer is dropped.
