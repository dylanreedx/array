# Array

Array is a native macOS spatial workspace for coding agents: projects, agent
tiles, terminals, browsers, and dev servers live together on one infinite
canvas, so parallel work stays visible instead of stacking up in hidden tabs.
Swift/AppKit, SwiftPM (no Xcode project), hand-assembled .app bundle,
GhosttyKit for terminals, Sparkle for updates. Distributed to a friends alpha
from [arrayapp.dev](https://arrayapp.dev).

This file is the orientation for anyone (human or agent) working in the repo.
Docs index: [docs/README.md](docs/README.md). Release runbook:
[RELEASE.md](RELEASE.md). Versioning + ledger:
[docs/VERSIONING.md](docs/VERSIONING.md).

## What we can never compromise on

### 1. The user's real state is sacred

The prod copy in /Applications owns `~/Library/Application Support/Array` and
the `dev.arrayapp.macos` defaults domain. Dev builds and bare binaries are the
DEV channel (`AppChannel` in Core): "Array Dev" store, `.dev` defaults domain,
updater inert. Never point a dev build at prod state; QA additionally isolates
with `CONTINUUM_APP_SUPPORT` temp dirs.

**The split stops at the app's own state.** A PROJECT's state — canvas, tiles,
notes, managed sessions, lock — lives in `<project root>/.array/` and is keyed
by path, not by channel. Two installs pointed at one root will overwrite each
other's work no matter which channels they are (hazard 9). See the channel
section in
[docs/38-tickets/95-go-live.md](docs/38-tickets/95-go-live.md).

### 2. Witnessed behavior, not plausible behavior

Every change shows behavioural proof while it is built: run a targeted leg or
drive the real app. A leg joins the nightly suite only if it guards a whole bug
class; legs may be deleted when they stop earning their keep. If a claim has no
observed outcome, it isn't verified. The matrix (`scripts/run-matrix.sh`) is the
full cross-feature pass. `MATRIX_KNOWN_RED` has 1 entry as of this cleanup:
`--empty-workspace-creation-check` (its fixture omits registered Beta). Do not add
new expected failures silently.

**A witness must drive production and assert outcomes.** A check which calls a
checks-only entry point does not establish production behaviour. A source-string
assertion stayed green while a reviewer inverted the behaviour it claimed to
guard. And a registered check sitting after a red leg never ran: the old matrix
reported **4 of 135 app legs**, hiding discarded composer images until `865b0d3`.
Read the actual targeted result or the matrix's end report; registration alone
proves nothing. Keep continue-on-red accounting so a failure cannot hide later
checks.

**Who runs a witness, and when to stop.**

- The agent making a change supplies behavioural proof, and while building runs
  only the targeted legs that change touches.
- Reviewers and leads read the report and the diff. They do not re-run checks
  reported as passing; they act on a named failure or gap.
- The full matrix runs nightly or once before a release by its owner
  ([RELEASE.md](RELEASE.md)). Use targeted proof during feature work.
- Cosmetic or text-only changes (copy, docs, comments) get no test run.

### 3. CLIs own their auth — never API keys

Provider authentication is always the CLI's own login flow (pi's
`/login <provider>`, claude's login, codex's login — OAuth). Array observes
readiness (`pi auth check`), never stores credentials, never guides users to
paste API keys, and never re-implements a provider's auth.

### 4. Identity is two-layered, deliberately

The app is **Array** (bundle id `dev.arrayapp.macos`) everywhere a user can
see. Internal module names (`ContinuumRevived*`), historical tickets, and
legacy fixtures still say Continuum — that is intentional. Never rename
modules, never global find-replace the old name.

### 5. Exact model ids

`pi --model` takes a pattern; partial ids fuzzy-match and run the wrong model
silently. Every offered id is fully qualified (`provider/model`) and comes
verbatim from the CLI that runs it — pi's `--list-models`, claude's `initialize`
handshake, codex's `model/list` — live-probed at startup (`AgentModelCatalog`).
No model list or default model is written into the source: a hand-kept claude
list hid Opus 5.5 for a release. `AgentCatalogQAFixture` stands in for the CLIs
in checks only; a live app whose probe found nothing offers nothing.

### 6. Every notification path is explicit and maintained

[Notification paths](docs/internals/notification-paths.md) is the maintained
inventory for Array-owned phone pushes/actions, badges, widgets, Live Activities,
Mac agent alerts/sounds and diagnostic senders. Any change to a notification
trigger, policy, recipient, payload, delivery surface, suppression, retry or tap
action must update its stable path ID in that map in the same change. Record
quiet and failure outcomes too; keep proposed behavior distinct from implemented
and witnessed behavior. No unclassified official notification path may ship.
Substantive notification changes require behavioral witnesses reported by the
matrix; documentation or source-string checks alone do not establish confidence.

## A small glossary

- **Tile** — one surface on the canvas: terminal, browser, file tree, diff
  review, note, or managed agent.
- **Zone** — a named region of the canvas grouping tiles.
- **Workspace / project** — a project is a filesystem root; the registry
  (`registry.json` in the app-support dir) records projects, workspaces, and
  the last-active pointers.
- **Managed agent** — an agent tile Array runs headlessly through one persisted strict harness: **Claude Code** (`ClaudeAgentRunner`), **Codex** (`CodexAgentRunner`), or **Pi** (`PiAgentRunner`). Settings seed new agents only; every existing record owns its runner, catalogue, readiness, transcript format, auth/config, telemetry, and provider side channels. Selection never falls back to another CLI. Distinct from a *claude/codex tile*, which is a plain terminal running that CLI interactively.
- **Launch profile** — palette entry describing what a terminal tile runs
  (`shell`, `claude`, `codex`, `nvim`, `custom`) — `LaunchProfileRegistry`.
- **Channel** — prod vs dev identity (see non-negotiable #1). Covers the app's
  own state only; a project's `.array/` is shared across channels.
- **The preview app** — `~/Desktop/Array Dev.app` on `~/array-scratch`, rebuilt
  by `scripts/dev-app.sh`. Distinct from Dylan's workspace, the prod copy in
  /Applications, which agents leave alone.
- **The matrix** — `scripts/run-matrix.sh`, the full offline verification
  suite: build, iOS build, checks executables, app self-check legs, bundle
  probe.
- **Self-check / witness** — a deterministic `--*-check` flag handled in
  `ContinuumApp.main()` before AppKit runs.
- **KNOWN-RED** — a documented pre-existing failing gate (see go-live doc);
  never bisect it as a regression.

## Array UI components

New and changed features must use Array's existing styled components, typography,
spacing, colours and interaction patterns. Dropdowns and in-app choice menus use
`ChoiceButton` / `ChoicePopoverController` / `ChoiceListView`; do not introduce
stock `NSMenu`, `NSPopUpButton` or default SwiftUI picker styling for them. Reuse
or extend the shared component before creating a feature-specific control.
Verify the rendered result in light and dark appearances before presenting a
preview. Dylan's explicit design direction in this chat governs this rule.

## Where code lives

- `Sources/ContinuumRevived/` — the app target. `App/` (AppDelegate,
  supervisor, panels, spawner), `Canvas/` (tile NSViews),
  `TerminalEngine/` (GhosttyKit), `BrowserEngine/`.
- `Sources/ContinuumRevivedCore/` — platform-neutral core: registry, stores,
  launch profiles, agent records/providers, config types. Shared with iOS.
- `Sources/ContinuumRevivedSync/` — CloudKit/companion sync (gated off in the
  alpha).
- `Sources/ContinuumRevivedAgentContent/` / `…AgentUI/` — agent transcript
  semantics and shared agent-UI tokens. Dependency direction is one-way:
  Core → AgentContent/AgentUI, never the reverse.
- `Sources/ContinuumRevived*Checks/` — the checks executables (one per leg).
- `scripts/` — matrix, bundle assembly/verification, release pipeline,
  appcast.
- `Packaging/` — Info.plist (prod identity, dev defaults 0.1.0/1 — never
  version-bump in a commit) and the app icon.
- `docs/38-tickets/` — the ticket/program system; **history, do not move or
  rename** (code comments cite these paths). `docs/` proper is indexed by
  [docs/README.md](docs/README.md). `.plans/` holds numbered forward plans.
- `website/` — arrayapp.dev (Astro, deployed by Vercel from `main`), including
  `website/public/appcast.xml` (the Sparkle feed).

## The ways to hurt yourself

1. **Running a dev build against prod state** — see non-negotiable #1; the
   channel split makes the default safe, don't defeat it.
2. **Trusting a stale check binary** — always rebuild the checks product
   before believing a run (`swift build --product ContinuumRevivedCoreChecks`).
3. **HOME-based prefs isolation** — cfprefsd routes the standard defaults
   domain per-user regardless of `HOME`/`CFFIXED_USER_HOME`, and
   `defaults write <abs path>` writes the real domain. Only the channel split
   and explicit suite names isolate preferences.
4. **`grep -q` on a piped process under `set -o pipefail`** — grep exits at
   first match, SIGPIPE kills the producer, the pipeline "fails" though the
   work succeeded. Capture output first (see release-app.sh's notarize calls).
5. **Moving or renaming `docs/38-tickets/` files** — hundreds of code comments
   reference them as stable paths.
6. **Un-gated UI at boot** — anything that can present at startup must stay
   inert in QA (`--*-check` runs, `CONTINUUM_*` env) — the updater and the
   onboarding panel show the pattern.
7. **Guessing a `--*-check` flag** — an unknown flag falls through the whole
   check cascade and boots the FULL app (which then hangs your shell).
   Enumerate real flags from the source:
   `grep -oE '\-\-[a-z0-9-]+-check' Sources/ContinuumRevived/App/ContinuumApp.swift`.
8. **A new `TokenThemed` view** — the ui-probe census will hunt it: it must
   render in an appearance-sweep surface AND an adopted surface, its owner
   name goes in `tokenAdoptedOwners` with owner-scoped legal values
   (`UIProbeAppearance.swift`), and resting states paint `nil`, never
   `.clear` (a painted transparent is an unregistered literal).
9. **Spawning a tile through `canvasView.install` + `saveCanvas(canvasState)`.**
   The canvas has TWO models for project tiles. At boot the flat
   `canvasState.tiles` (WORLD frames) owns the active project; once
   `WorkspaceRuntime` has called `setZones`, the active project's tiles live in a
   `ZoneLayer` (ZONE-LOCAL frames). Since the confidence pass (S2),
   `retireFlatCompatibilityScene` empties the flat collection, and once it is
   retired `installProjectTile` refuses a zone with no layer (`.unplaced`)
   instead of installing flat; a spawn's scope lookup builds the missing layer.
   Before that, a spawn that ignored this installed into a stale model,
   frames the tile against a zone that is no longer on screen, and persists it
   through the wrong project's store — this is exactly what file opening did
   until `.plans/15`. Use `CanvasNSView.installProjectTile` and
   `TileSpawner.makeProjectTilePlacement`.

   **Corrected 2026-08-22 (`.plans/46`), verified at `09de0b0`.** This hazard
   used to say terminal, note, browser and agent spawns were unmigrated. **All
   four are migrated**, and so, since then, are `spawnRunArtifacts` and
   `spawnDiffReviewFromPalette` (`makePlacement` no longer exists). The `installInitial*` boot walk
   (`ContinuumApp.swift:4053-4075`) and its `TileSpawner` helpers
   (`installNoteTile`, `installFileTile`, `installRunArtifactsTile`) are
   deliberately flat and boot-only.

   **Corrected again 2026-08-23 (M1.10). Yesterday's note claimed the placeholder
   and persistence hazards were "fixed". They were not fixed — they were
   *unreachable*, which is worse, because it made a whole milestone look green.**

   `WorkspaceRuntime.canvasView` is written in exactly one place,
   `install(into:appRegistry:)`, and **no production code had ever called it**
   since the method was introduced in `93c68f43`. Every canvas call in
   `switchWorkspace` optional-chained through nil, so switching workspaces
   changed the document, the registry and the toolbar header and left the
   previous workspace's tiles on screen. The ZoneLayer world existed only in
   checks — and the six M1 scene witnesses were green because each one called
   `install(into:)` itself first.

   Production now calls `WorkspaceRuntime.adoptCanvas(_:)` from
   `AppDelegate.mountWorkspaceSceneAtBoot`, and `switchWorkspace` **throws**
   rather than silently doing the document half. `--workspace-scene-owner-check`
   drives that mount, never `install(into:)`; that constraint is the ticket.

   **What a scene witness owes.** Drive `mountWorkspaceSceneAtBoot`. A check that
   calls `install(into:)` is testing a checks-only entry point.

   **What a new SPAWN owes (`.plans/47`, 2026-08-23).** One `targetZoneId`, used
   for all four of: `makeProjectTilePlacement`, the sibling set the automatic
   placement dodges, `zPositionAbove`, and `installProjectTile`. Framing against
   `activeProjectZonePlacement` while installing into `creationScope?.zoneId` is
   invisible for as long as those two cannot differ, and displaces the tile by the
   difference of the zone origins the moment they can — which is now, because
   clicking, focusing, creating a zone and panning all re-point the armed zone.
   A witness that asserts the zone STAMP stays green through exactly this bug;
   assert the tile's world frame against the zone's world rect.

   The armed zone has ONE writer, `WorkspaceRuntime.setActiveZone(_:reason:)`,
   which writes `document.lastActiveZoneId` (whence `activeController`) and
   `canvasView.setActiveProjectZone` (whence the creation scope and every
   placement) together. Writing one without the other is the defect it replaced.
   A project-less zone must never arm: `activeController` is nil for one, so
   arming it disarms creation entirely.

   **What a new tile kind owes.** Add it to `makeHydratedTileView` if it can be
   built from the persisted `Tile` alone; otherwise to Phase B, which needs the
   layer installed first, must go through `retireOrphanedRuntimes` so one tile
   can never own two runtimes, and must not re-tidy the zone (use
   `materializeProjectTile`, which moves nothing). Everything resolves through
   `controller(for: projectId)`, never the active project. Do NOT share the
   `installInitial*` boot walk: it mints missing `noteId`s and writes the canvas
   as a side effect, which a render path must not repeat. Still unhydrated after
   a switch: `browserInspector` (ticket/conductor queue and diff review are built
   in Phase A).

   **Three invariants that now hold, and that new code must not break.**

   - **Frame space.** `canvas.json` holds WORLD frames; a `ZoneLayer` holds
     ZONE-LOCAL. Convert at the model boundary only — `WorkspaceRuntime`'s
     `memberTiles` on the way in, `CanvasNSView.tilesInWorldFrames(forProjectId:)`
     on the way out. Persisting zone-local moves every tile by its zone origin the
     next time the flat boot path reads the file.
   - **Membership.** A tile's `zoneId` can name another project's zone — ordinary
     dragging produces that, because the boot live-zone set holds every zone in
     the document. `CanvasEngine.resolveZoneMembership` rescues those into the
     project's own zone by geometry, never across a project boundary, never
     dropping a tile and never moving one. A stamp naming a zone this document
     does not contain belongs to another workspace and is left alone.
   - **One owner for zones.** `liveZones`/`zoneChromeViews` (Model B) own zone
     geometry, chrome and every gesture — move, resize, rename, close, hit-test,
     drop membership. A `ZoneLayer` owns tiles only. `setZones` writes Model B
     from the document's whole zone set, not just the installed layers: a zone
     below the live hydration tier still has to draw and still has to be
     navigable.

   Persistence: `persistProjectCanvas` and `flushCanvasSave` both route through
   `CanvasNSView.canvasStateForPersistence`, over the pure
   `CanvasEngine.mergeProjectTilesForPersistence`. The rule is *cover, then
   replace* — a persisted tile may only vanish when its own zone is installed and
   it is nonetheless absent. `state.tiles = tiles` erases every tile of the
   project living in a zone below the live tier.

10. **Two installs on ONE project root.** The channel split covers Application
   Support and the defaults domain. It does NOT cover a project: the canvas,
   tiles, notes, managed sessions and lock live in `<root>/.array/`, keyed by
   the filesystem path and nothing else. Two apps on one root share those files
   and the last writer wins — this really happened, and it took a canvas from
   nine tiles to one. `.array/lock` is an exclusive `flock`, so they cannot even
   be open at once; and because agent TILES live in the shared canvas while
   agent RECORDS are channel-split, the second app mints a duplicate agent for
   every tile it finds no record for. Give each install its own root.

11. **The workspace API and the pi bridge (CX-01, `.plans/59`).** Three things
   new code must not undo. (a) `WorkspaceRuntime.openDocument` is split: the
   click path keeps its navigation, active-controller fallback and focus entry;
   `preflightExplicitOpen` → `ensureSpawner` → `executeOpen` is the API path and
   must never arm a zone, switch a workspace, fall back to the active project,
   flat-install into an unhydrated zone or pick one of two same-document tiles —
   it returns `presentation_required` / `unsupported` instead. (b)
   `WorkspaceRuntime.interactionGeneration` bumps ONLY at user seams
   (`setActiveZone` for non-camera reasons, `switchWorkspace`, the tile-focus
   click monitor, `CanvasNSView.onUserCameraChange` from the camera driver or a
   pointer pan). A programmatic `setViewport`/`enterScope` must not bump it, or
   the API's own reveal defers itself. (c) `PiEventTranslator` now CONSUMES
   `extension_ui_request` frames whose `title` is an `array.workspace.v1`
   envelope and the runner answers them with `extension_ui_response` on the pi-
   minted id; every other dialog stays dropped. Replies are written only from
   the runner's `bridgeQueue` — answering inside a translator hook deadlocks on
   the transport queue. Witnesses: `--workspace-api-open-check`,
   `--workspace-api-grants-check`, `--workspace-api-pi-bridge-check`, and the
   CoreChecks arms `--workspace-api-contract-check` /
   `--pi-host-tool-bridge-check`. The bundled `continuum-workspace-tools.ts` is
   loaded by `-e` only and is never installed into `~/.pi`.

   **What a new user-editable property owes (`.plans/77`).** Classify its real
   coding key in `WorkspaceAPIExposure`: `exposed(operation)`,
   `notExposed("reason")`, or `internal` for host-owned state. The matrix's
   `--workspace-api-exposure-check` audits agent, tile, tile-metadata and zone
   keys; a new unclassified field is RED. An exposed property also owes a
   published operation and a witness through the production workspace API,
   including grants, persistence and visible outcomes. Agent identity colour
   and agent names use `agent.update`; see [the colour note](docs/internals/workspace-agent-colour.md)
   and [the rename note](docs/internals/workspace-agent-rename.md). A proactive
   agent rename never replaces a name the user typed.

12. **Hand-listing harnesses.** `harness == .claudeCode || harness == .codex`
   is how Gemini shipped without Managed mode. Ask the capability table
   (`AgentHarness.support(_:)`) instead, and treat a new harness as done only
   when `--harness-parity-check` is green. See "Adding a harness" in
   [docs/internals/providers.md](docs/internals/providers.md).

## Running the app while Dylan is using it

Two installs, split by ROLE. Never by project — see hazard 9.

- **`/Applications/Array.app` is Dylan's workspace.** Prod channel, owns
  `~/Documents/personal`. He works in it all day. **Never rebuild it, never
  quit it, never point anything else at its project root.** It changes only
  when a real release ships (RELEASE.md) and he takes the update.
- **`~/Desktop/Array Dev.app` is the preview window.** Dev channel, pinned to
  `~/array-scratch`. Rebuild and relaunch it as often as you like; nothing in
  it is meant to survive.

```sh
scripts/dev-app.sh              # quit, rebuild, relaunch — ~16s
scripts/dev-app.sh --no-launch  # rebuild only
```

**Use that script; do not hand-roll the loop.** Four things it gets right that
cost a session to learn:

1. **Debug, never `--configuration release`.** Release is whole-module
   optimization — every edit recompiles the world, 12–16 minutes, to look at a UI
   change. Debug is incremental: ~15s. Release configuration is for shipping.
2. **`CONTINUUM_PROJECT_ROOT` pins the project**, and it is the first rung of
   `ProjectRootResolver.resolve()` — ahead of the registry's last-active
   project. Wiping the dev store is NOT enough on its own; the app re-adopts
   the last root it knew.
3. **`open --env …`, never `App.app/Contents/MacOS/Array` directly.** The
   direct executable makes the app a child of the calling shell, so it dies
   when that shell's process group is torn down — which is exactly what happens
   when an agent runs a script. `nohup`/`disown` does not save it. Verify a
   launch AFTER your tool call returns, not while your shell is still alive.
4. **The scratch root is outside `~/Documents`.** `Documents`, `Desktop` and
   `Downloads` need an explicit folder grant
   (`requiresExplicitProjectFolderGrant`), and the dev bundle's ad-hoc
   signature changes on every rebuild, so that modal returns every launch — the
   app just sits there, apparently booting to nothing.

## Benches

A **bench** is one ticket's isolated workspace: a worktree, its `.build`, its
`qa-runs`, any preview bundle it minted. Benches are how parallel work stays
safe here. Array now removes a finished helper's checkout, `.build` included,
when it is clean. Nothing reclaims a ticket's own bench, so returning it is the
last step of the ticket rather than a chore after it.

`scripts/benches.sh` reports every bench and whether it is safe to return. Run
it when you pick work up, and again before calling a ticket done.

- **Cleanups go through `scripts/benches.sh`.** Remove only what `--safe`
  prints, strip build output only from what `--strippable` prints, and never
  delete or strip a bench listed IN USE by hand.
- **Benches live at `<repo>/.worktrees/<slug>`**, slug named for the ticket
  (`tr04-slash-dispatch`). One home means one inventory. Spreading them over
  sibling `Array-*` directories, `/tmp`, and a tool's own `worktrees/` is how
  55 benches and ~185GB accumulated unnoticed by 0.7.20.
- **`git worktree add`, never `git clone`.** A worktree shares the canonical
  object store, so its commits survive in the repo even if the directory is
  deleted. A clone's do not — delete it and the history is gone, with no
  reflog and nothing dangling to recover. Two clones still sit in
  `.worktrees/` holding commits this repo has never seen.
- **A ticket is done when `git worktree remove` succeeds.** It refuses on a
  dirty tree; treat the refusal as the finding it is and resolve the work,
  rather than reaching for `--force`.
- **Confirm landing by subject, not by `git cherry`.** Patch-ids change under
  cherry-pick, squash and adapted rebase, so `git cherry` and `--no-merged`
  keep calling landed work unmerged: all eight commits on
  `array/transcript-renovation` read as orphaned for three weeks after every
  one had shipped. `scripts/benches.sh` matches subjects against
  `origin/array/integration`.
- **One shared preview bundle.** `~/Desktop/Array Dev.app` is rebuilt in place
  by `scripts/dev-app.sh` — reuse it. A program that genuinely needs its own
  (`capture-sidebar-96.sh`) points `DEV_APP_PATH` into `~/array-scratch/apps/`
  and removes it when the program closes. Per-ticket bundles left on the
  Desktop reached ten copies at 130MB each.
- **`qa-runs/` is disposable and grows without limit** — 5,398 runs and 17GB
  before its first prune. Keep the run you are reading, drop the rest:
  `find qa-runs -maxdepth 1 -mindepth 1 -mtime +7 -exec rm -rf {} +`.

## Verifying

### Never touch the live tmux server from automated checks

Array's live terminal sessions use the user's default tmux socket. Connecting
automated checks or ad-hoc probes to that socket can crash or disrupt the live
app. **Never run tmux, CoreChecks real-tmux coverage, or an app tmux self-check
against the default socket while Array may be running.** Every automated tmux
verification must set `TMUX_TMPDIR` to a unique disposable directory under
`/tmp`, explicitly unset inherited `TMUX` and `TMUX_PANE`, start its own
disposable tmux server in that namespace, and verify `#{socket_path}` is inside
that directory before running a suite. Clean up only that namespace. Do not
inspect, list, attach to, select in, or kill
sessions on the default server. If a check cannot honor this isolation, leave
it unverified rather than touching the live server.

Managed Pi, Claude, and Codex runners mark their descendants with
`CONTINUUM_ARRAY_MANAGED_AGENT=1`. CoreChecks uses that marker to defer only
its deliberate crash subprocesses: macOS attributes those crash witnesses to
the GUI host, and they have terminated a live self-hosting Array process.
External terminal/CI runs do not carry the marker and retain the complete
crash-witness gate. Never unset or override the marker from an Array-managed
agent to force those witnesses; run them externally instead.

- Full gate: `scripts/run-matrix.sh`. One build phase precedes independent legs
  (4–6 workers by default; `ARRAY_MATRIX_JOBS` overrides), followed by a serial
  awake group. `--skip-awake` is the unattended mode; `--awake-only` runs that
  group at the Mac. The awake group refuses a locked or sleeping display.
  The exclusive regular-file flock at `${ARRAY_MATRIX_LOCK:-/tmp/array-matrix.lock}`
  lasts for the whole run and is shared with the release-build guard.
  The end report lists every leg, expected failures, unexpected passes, failures
  and wall seconds; `results.json` in the printed results directory contains
  `leg`, `status`, `seconds`. `ARRAY_MATRIX_RESULTS` selects that directory.
  Builds halt on failure; checks continue on red. Film scenes are opt-in via
  `CONTINUUM_CHECK_FILM_SCENES=1`. The two stale pixel-baseline legs were retired;
  **never** `CONTINUUM_UPDATE_BASELINES=1` to silence drift. The committed matrix
  inventory records additions and removals; regenerate it alongside those changes
  with `CONTINUUM_UPDATE_MATRIX_INVENTORY=1 scripts/check-matrix-inventory.sh`.
- Targeted, the default while building: `swift run ContinuumRevivedCoreChecks`,
  or a single app leg like
  `.build/debug/Array --onboarding-panel-check`. **Never guess a flag** — an
  unknown one falls through the cascade and boots the full app, hanging the
  shell. Enumerate:
  `grep -oE '\-\-[a-z0-9-]+-check' Sources/ContinuumRevived/App/ContinuumApp.swift | sort -u`
- Performance: a new tile, renderer, or document view goes through the checklist
  in [docs/internals/performance.md](docs/internals/performance.md) before it
  ships. One view per content item and any measurement inside `layout()` are how
  the Markdown tile froze the app for three releases; that file also lists the
  OS reports to read FIRST when something is slow, because reasoning about it
  cost two of those releases.
- Bundle: `scripts/check-app-bundle.sh` (dev channel by default;
  `--channel prod` for release verification). It asserts identity, Sparkle
  embedding, launch smoke, and pollution guards over the real dirs.

## Releases

Follow [RELEASE.md](RELEASE.md) exactly. The build number (CFBundleVersion)
is Sparkle's comparison field: +1 every release, never reused. Both DMG
assets every release (`Array.dmg` constant + `Array-X.Y.Z.dmg`), regenerate
the appcast, append the ledger row in [docs/VERSIONING.md](docs/VERSIONING.md).
Work lands on `array/integration` and fast-forwards to `main` (Vercel deploys
the site + feed from `main`).

## Git

- Commits only under Dylan's identity. No AI-attribution trailers, no
  Co-Authored-By. No exceptions.
- Never commit: the Sparkle private EdDSA key (Keychain-only), `releases/`,
  `.env`, QA stores, signing material.
