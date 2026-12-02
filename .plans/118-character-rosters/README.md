# 118 - Character rosters

Goal: an agent-icon set can hold any number of characters (all 964 Pokémon in
ONE set) through one uniform model for every kind of set, and loading never
blocks the app. Dylan: "way more uniform and non-blocking".

## Before (origin/array/integration e42440d0)

- `AgentCharacterTheme` held every character's text-grid art in memory.
  `maximumHelpers` 16, 4 MB file, 3,000,000-unit text cap: a Pokémon is ~190 KB
  of JSON, so 964 of them were 180 MB (68 sets); the validator took 11 s and
  600 MB RSS to read them.
- `AgentCharacterImports.scan` fully parsed EVERY file in the folder on every
  FSEvents reload, on the main thread.

## The model

One in-memory model for every set: `AgentCharacterTheme` is now a light index
(id, title, scale, frame size, `characterNames`) plus art that is either HELD
(a Duckherd file, a built-in pack: `characters`) or LOADED ON DEMAND
(`artSource: AgentCharacterArtSource`). Everything that must work for every set
uses `characterCount`, `characterNames`, `character(at:)` (blocking for a lazy
set, so off-main only) and `residentCharacter(at:)` (never reads a file).
`characters` stays for held sets and is empty for a lazy one.

Duckherd JSON is accepted exactly as before (the corpus pins its verdicts) and
feeds the same model, held. Its helper count is no longer capped (2026-12-01:
`maximumHelpers` is a 5,000 hostile-file guard, like a roster's); what bounds a
held set's memory is its 4 MB file cap, whose message now says 4 MB. A set
bigger than that is a roster.

## Image roster format

A folder in the characters folder: `roster.json` plus one folder per character
holding `walkR walkL idleR idleL sleep` `.gif`.

    {"arrayRoster":1,"id":"pokemon","title":"Pokémon","scale":4,
     "characters":[{"name":"Bulbasaur","dir":"0001-Bulbasaur"}, ...]}

Importing a folder of `NNNN-Name/` folders as it comes (the herdr-pokemon
layout) copies each character's five GIFs and writes `roster.json`
(`AgentCharacterRoster.importFolder`, run off-main by Settings). Animation
mapping is `convert.py`'s: run/dabble = walkR, read/type = idleR, think = idleL,
failed/asleep = sleep, feet on the slot floor, fit-scaled into 20x12 pt.

Caps are per character, never per set: GIF <= 512 KB, <= 64 frames, <= 512 px a
side, <= 400 colours (quantized past that), name <= 30. The index <= 2 MB and
<= 5000 characters; `dir` is a plain folder name (no path). A character that
breaks a cap is left out of the import or fails alone at load; the set stands.

## Non-blocking

- Scan reads only `roster.json`; no image decoded. Verdicts are memoized by
  (size, mtime), so a reload reads only what changed. The FSEvents path scans
  off the main thread (`userThemesChangedOnDisk`); checks use the `...Now` twin.
- Assigning: `AgentCharacterController.atlas(theme:...)` answers nil for a lazy
  character, requests a load, and a change notification redraws surfaces when it
  lands. Decode and atlas pixel layout run on a utility task; only the
  `CGImage` wrapper is made on main.
- Memory: the source keeps <= 24 decoded characters; the controller <= 256
  atlases for the shown set. Settings' preview shows the first 16 rows.

## Witnesses (registered in `scripts/run-matrix.sh`)

- `ContinuumRevivedCoreChecks --agent-character-roster-check`: 1,025 as one set,
  scan/list decode 0 images and an unchanged folder reads 0 files, loading one
  character decodes exactly its 5 GIFs and 0 on main, <= 24 resident after
  loading all 1,025, per-character caps, hostile index, Duckherd verdicts and
  re-read counts.
- `Array --character-roster-check`: real Settings import (async), controller
  returns nil then the atlas, 1 character loaded for 1 agent, 0 main-thread
  decodes, the real sidebar row draws it, bounded preview, removal.

## Big sets on the surfaces that list names (2026-12-01)

- The tile's Icon menu groups a set over 40 names by first letter
  (`AgentCharacterMenuGroups`), so no menu is a thousand rows.
- `agent.update` with an unknown `character` lists every name only for a set of
  40 or fewer; a bigger one says the count and the names containing what was
  asked (`AgentCharacterCopy.unknownCharacterMessage`), so sending part of a name
  is how an agent lists a big set.
- Settings' grid shows the first 16 rows and says how many there are.

## Open

- The Icon menu is still an NSMenu (as every tile title-bar menu is); a
  searchable ChoiceListView would need search and row virtualization added to
  the shared component.
- A shared agent's guest receives a Duckherd file over the wire; a roster set
  is not published, so a guest falls back to its own set.
- The validator reports a roster's names only (no frame counts).
