# Canvas performance history: every attempt, and what is left

Written 2026-10-24, after 0.7.31 (build 82) shipped and Dylan said "performance
doesn't feel different". Built from seven research passes, each written up in
`sources/`:

| file | covers |
|---|---|
| `sources/early-plans-and-docs.md` | `.plans/21`–`40`, `docs/internals/performance*.md`, research and TDD docs (Aug 13–19) |
| `sources/later-plans-tickets-memory.md` | `.plans/41`–`82`, tickets, Claude memory, the release ledger |
| `sources/git-history.md` | every perf commit on every ref, reverts, benches, silenced gates |
| `sources/measurement-runs.md` | every number on disk, the 60-finding audit's status, every harness and its blind spots |
| `sources/claude-sessions.md` | Dylan's own words over time, ideas argued in conversation |
| `sources/codex-sessions.md` | Codex's six perf programs, including discarded experiments |
| `sources/current-code-mechanisms.md` | what the 0.7.31 code actually does per pan step, zoom step, settle and launch |

Read this file first. Go to a source file for numbers and paths.

---

## 1. The short version

1. **Pan was fixed structurally in August. Zoom never was.** A pan moves one
   view's origin. A zoom changes one view's size, and macOS then updates every
   view inside it, on screen or not. That is measured at about 3 ms per mounted
   agent tile per zoom frame (`canvas.geometry-hold-probe`, Aug 14; still true Oct 23).
2. **Everything since has been ways to have fewer real views in that tree**:
   pictures of quiet tiles (residency, Aug 18–19), far parking (Oct 23). Each
   covers only some tile kinds. Terminals and browsers are never covered.
3. **The one idea measured to remove almost all zoom cost was never built**:
   hold the real geometry during a pinch and lay out once at the end (98.5% of
   the cost, Aug 14). The only version tried showed blank placeholder tiles, and
   Dylan rejected it ("WE NEED FULL DETAIL WHEN ZOOMING", Aug 17).
4. **Nothing has ever measured what reaches the screen in Dylan's real app.**
   Almost every number is a Debug layout probe. The one harness that counts
   frames on screen (Codex's, Oct 22) is uncommitted, uses a stress scene, and
   its best result is 2.5 zoom and 6–7 pan updates per second. The one
   Instruments trace recorded zero frame rows.
5. **The perf gates went quiet.** Zoom, magnify and gesture-transition checks have
   been KNOWN-RED since Aug 14–21 (the "host calibration" reason was never proven).
   The display-dependent checks, including the far-parking ones, are skipped
   whenever `CONTINUUM_SKIP_UI_BASELINES=1`, which includes the 0.7.31 release run.
   One check passes on an empty canvas.
6. **The same bugs keep coming back in new places.** Text measured inside
   `layout()` was fixed six times. Assigning a frame that has not changed was fixed
   seven times. 0.5.6–0.5.8 re-broke the "no work per tile per frame" rule in four
   places within three days of 0.5.1.
7. **Dylan's worst verdicts are about seams, not steady speed**: blur turning
   sharp, blank tiles, zones appearing mid-gesture, the first movement of a pan.
   His pattern has repeated twice: a peak ("HOLY SHIT IT FEELS GOOD!!!", Aug 19),
   erosion as features land ("stutters and choppy ness", Aug 22), a new program,
   "doesn't feel different" (Oct 24).

---

## 2. Timeline

| when | what happened | outcome |
|---|---|---|
| Jun 12–16 | Zoom as a transform; zone hydration tiers; browser/terminal snapshot seams; live web view budget | Snapshot seams later found to have no callers |
| Aug 10–12 (0.4.x) | Markdown preview built one view per block and hung the app for three releases | 400-block cap, prose row-height cache |
| Aug 13 | First pan/zoom budgets. Pan 0.36 ms/step; zoom 32 ms/step with 5,474 text measurements | Pan: write only changed geometry |
| Aug 14 | The big day. Float-tolerant compare; retained world plane (camera = one view); content inset decoupled (zoom 49 → 4.7 ms in the probe); unified camera driver; chrome buckets; symbol bitmaps; geometry-hold probe (98.5%); NSScrollView magnification and pinch snapshot rejected | Dylan: pan "great", zoom "almost the same, very choppy", then "they feel unified … best it has felt" |
| Aug 15–17 | Frame HUD; proxy shells measured (0.02 ms) and dogfooded; 0.5.0 ships | Shells rejected by Dylan. 0.5.0 ran his real 20-tile workspace at about 1 FPS while zooming; never explained |
| Aug 18 | Residency: quiet tiles shown as pictures, bodies parked. "Surfaced only in motion" refuted (119 ms to enter motion). Option A chosen. Width jiggle (±1.3 pt per zoom step) found; 2 pt hysteresis | Dylan: "unusably laggy" → "OMG IT FEELS OK" → "HOLY SHIT IT FEELS GOOD!!!" |
| Aug 19 | 17 commits: storm cap, park hidden and clipped, occlusion sleep, ants freeze, git off activation, gesture hold, one-beat sharpen, density caps | 0.5.1 ships. Residency default OFF; ON for Dylan via a defaults key |
| Aug 20–21 | 0.5.6–0.5.8: overlays on the camera path, jelly solver per mouse event | Erosion. Two perf gates moved to KNOWN-RED as "host calibration". Audit `.plans/44` |
| Aug 22–25 | Transcript program: the delta gate drove code with no callers (93 ms real vs 5.7 reported), fixed to ~5.9 ms | Dylan: "degraded especially when zooming" |
| Aug 31 | WS3 "performance and soak" workstream defined | Never started |
| Sep 1–4 | Spatial index (O(visible)); 0.7.12: 128 file tiles zoom at p95 ~30 ms (33 ms gate) via cached previews, vector zone fills, lighter close button; 7 other render tweaks tried and dropped | File previews only; agents unchanged |
| Sep 28 | `--file-tile-zoom-check` moved to KNOWN-RED (compositor drift) | Dense-file zoom ungated since |
| Oct 11 | Warm workspace switch | Proved by counts, not timing |
| Oct 16 | Film capture found real zoom shimmer: borders and text round to whole pixels separately each frame (up to 5.6 px drift) | Film stopped zooming; the app was not changed |
| Oct 22–23 | Codex audit (60 findings) and motion harness. Camera pacing (zoom 0.5 → 2.5/s), retained transcript cells (pan 4.3 → 6.5/s) | Codex: "Consistent smooth motion is NOT achieved" |
| Oct 23–24 | Detaching never-visible tiles doubled zoom and pan in the harness → far parking. Its own A/B was invalid (window covered) | Shipped unmeasured |
| Oct 24 | Live profile of 0.7.30: main thread saturated; transcript 30–51%, sidebar ~25%, camera only 6–15%. Four fixes. 0.7.31 ships | Dylan: "performance doesn't feel different" |

---

## 3. Inventory: what has been tried

Status words: **shipped**, **rejected** (tried and refused), **reverted** (built,
then removed), **probe only** (measured, never a feature), **open** (proposed, not
done).

### 3a. Making the camera cheap

| idea | attempts | result | status |
|---|---|---|---|
| Write only changed tile geometry, with float tolerance | `347c1698`, `b6bcf0bc` | pan 39.9 → 5.4 ms at 48 tiles | shipped |
| Retained world plane (camera is one view's bounds) | `ddbf52da` | 18,720 → 0 tile writes; zoom unchanged | shipped |
| Suppress `autoresizesSubviews` during zoom | Aug 13 | worse, 61.7 ms | rejected |
| Chrome only for visible tiles, bucketed to 4 steps per octave | `11a21de6`, `84897d75` | slope 23 → 1.9 ms | shipped; causes a visible chrome snap every ~19% |
| SF Symbols frozen to bitmaps | `574e7f72` | "improved feel, did not change the defect class" | shipped |
| One camera driver, display-paced, glide | `7e767e95` | fixed the zoom-then-pan seam | shipped |
| Pace commits from completion | `3e3d86e9` | zoom 0.5 → 2.5 states/s | shipped |
| `ARRAY_EXP_ZOOM_CACHE` (let CA scale content mid-gesture) | `64eb702a`, `11a21de6` | placebo: suppressed a layer that draws nothing | reverted |
| Timer momentum | `11a21de6` | unmasked the lag | reverted, rebuilt display-linked |
| NSScrollView magnification | probe `208bd930` | same cascade, 32–44 ms | rejected |
| Snapshot of the viewport at pinch start | probe | 22 ms and 24 MiB per capture; misses terminal/browser | rejected |
| Transform AppKit's backing layer / layer-hosting view holding native tiles | design | against Apple's rules | rejected without measuring |
| Synthetic shells while zooming (geometry held) | dogfooded Aug 16–17 | 0.02 ms, but tiles lost detail | **rejected by Dylan**, code removed |
| Hold real geometry during the pinch, bake once at settle | probe `2682a296` | 98.5% recoverable; the one bake costs ~3 ms per tile (138 ms at 50) | **probe only** |
| `layerContentsRedrawPolicy = .onSetNeedsDisplay` | recursive, Sep 4 (twice) | small difference, then none | rejected (recursive). The scoped version on overlays was never run |
| Remove `CanvasNSView`'s three toast constraints | `.plans/44` F9 | — | open |
| Five `isFlipped` getters (109 samples), one combined bounds write | Codex Oct 23 | — | open |
| Metal / own renderer | discussed Aug 14, 17, 18 | "Replacing a 0.05 ms compositor cannot fix a 1,000 ms producer/layout frame" | not pursued |

### 3b. Fewer real views in the tree

| idea | attempts | result | status |
|---|---|---|---|
| Snapshot tiers for browsers/terminals | Jun | no production callers | dead |
| Residency, surfaced only in motion | `10c49c25` | 119 ms to enter motion, twice per gesture | rejected |
| Always-surfaced, baked from the park | Aug 18 | parked bakes unfaithful and frozen | rejected |
| Option A: native while live, picture while quiet | `298a8100` + 0.5.1 fixes | usable at 89 tiles; ~3 ms per live tile per frame | shipped, **default OFF**; ON in Dylan's install (`continuum.tileSurfaceResidency.enabled = 1`, verified 2026-10-24) |
| Mid-gesture crossings: allowed → capped → banned | Aug 18–19 | 738 crossings in 2m45s caused flicker | ended as "nothing crosses during a gesture" |
| Sharpen: per step → 2 per pass → whole viewport in one beat | Aug 18–19 | rationing made a "pop parade" | one beat, shipped |
| Hide the park; clip the park and canvas | `bb321f1a`, `42e54d03` | hidden parked trees stopped costing 2–3 s per 20 s | shipped |
| File previews surfaced by default | `f151c05a` | 128 tiles p95 ~30 ms | shipped (files only) |
| Far parking (no bitmap, > half a viewport away) | `ff881cd2` | rough detach doubled rates; shipped code unmeasured | shipped; agents, notes, files only |
| Picture for terminals (Ghostty) and browsers (WKWebView) | named repeatedly | — | open |
| Uninstall zones that leave the live tier | audit V02 | — | open: once loaded, a zone's views stay all session |

### 3c. Text measurement and transcripts

| idea | attempts | result | status |
|---|---|---|---|
| Measure-once caches and unchanged-frame guards | `7df3bd73`, `f00da987`, `a04e694a`, `b54427e2`, `b0171c6f`, `81bb3717` | each fixed one place | shipped, six times |
| 2 pt width hysteresis | `125e255d` | 4,310 → 0 measurements per gesture | shipped |
| Incremental transcript rows; delta on the real seam | `a19ed1a1`, `c2594a16` | 93 → 5.9 ms per delta | shipped |
| Retain unchanged transcript cells | `81bb3717` | pan 4.3 → 6.5/s; caused blank rows, fixed `f1c531f2` | shipped |
| Reuse one TextKit stack | Oct 23 | no gain, 10% slower per call | reverted |
| Measurement-cache eviction | `2ccc5540` | premise did not reproduce | reverted |
| Markdown virtualization; real-row bound (one list = 1,200 views) | since Aug 12 | — | open |
| Streaming ingest still O(history): 36.7 ms per new paragraph at 500 rows | audit S02–S09 | — | open |
| Gyro rebuilds 12 keyframe animations every layout | `.plans/49` | — | open |
| Transcript updates aware of camera motion (30 Hz per agent today) | audit V01 | — | open |

### 3d. Background work competing for the main thread

| idea | status |
|---|---|
| Marching ants frozen when inactive; occlusion sleep; git off activation | shipped Aug 19 |
| Sidebar: pushes from memory (0.7.27); settle nudge repaints one row; pushes no longer starve (0.7.31) | shipped |
| Redaction regex compiled once; jump hint sized; one backups scan per save | shipped 0.7.31 |
| Agent saves off the main thread | **open** (only the scan was halved) |
| Observer-removal churn when views are thrown away (4–13% in a 2-day session) | open |
| 1 Hz file polling on main; conductor queue `Thread.sleep` on main | open |
| Residency hold also during tile and zone drags | proposed twice, open |

---

## 4. Dylan's rules (binding on any new design)

1. "it needs to work and can't notice any disadvantages due to this, any UX discrepancies" (Aug 18).
2. Full detail when zooming. No placeholder or low-detail tiles (Aug 17).
3. No tile-count limit (Aug 18).
4. "streaming is streaming regardless of size" (Aug 18).
5. During a zoom: "Hold, sharpen once at the end" (Aug 19). But also: "it should be low res only off of screen" (Aug 20). These two are in tension and were never reconciled.
6. "keep the UX, make it cheap": never undo a visible improvement to win speed (Aug 25).
7. Far parking: on by default; a briefly stale tile on a very fast pan is fine; a focused tile is never parked (Oct 23).
8. "The experience must be smooth with no subtle abrupt, jumped or spikes of lag" — the first movement of a pan counts (Oct 24).
9. Process: think before building; measure the real thing; checks never take the screen; no tests for trivial changes.

---

## 5. Measurement: what we have and what it cannot see

- **Debug layout probes** (`PerfScenarios`, the matrix perf legs): count work. Blind
  to drawing, the CA commit and the screen. Twice green while Dylan felt the opposite.
- **The gesture log** (`continuum.canvas` / `gesture`, always on in production):
  per-gesture p50 and p95 frame, gap, measure counts. Blind to the first frame and
  the single worst frame. Charges between-gesture work to the next gesture. It is the
  only data we have from Dylan's real app.
- **`sample` of the real process**: found every real cause in August and October.
  Needs the gesture happening, and is not an A/B.
- **Codex's motion harness** (uncommitted, `.worktrees/canvas-motion-perf`): counts
  composited camera states with ScreenCaptureKit. The only screen-level measure.
  Needs an idle machine, an unlocked display and an uncovered window.
- **Never measured**: real presented frames (vsync), WindowServer/GPU share, Dylan's
  real canvas replayed, pinch (no synthetic pinch exists; `postToPid` scroll events
  are dropped).
- **26 numbers were later found wrong**; see `sources/measurement-runs.md` §4.

---

## 6. Corrections to claims made in this session

1. "Residency has been off in your app since August." Wrong. Dylan's install has
   it on via defaults (checked 2026-10-24). It is off by default for everyone else.
2. "Zoom shows pictures, then sharpens" was offered as a new idea. It is Dylan's
   Aug 19 ruling, shipped in 0.5.1.
3. "Picture by default, live as the exception" was offered as outside the box.
   It has been tried in four forms (Jun tiers, zoom cache, residency, far
   parking), and its picture-to-live seam produced Dylan's worst verdicts.
4. "Far parking doubled the frame rate." Only the rough diagnostic did. The
   shipped code is unmeasured.

---

## 7. What has genuinely not been tried

Ordered by how directly each matches what Dylan feels now. None is a
recommendation yet; each needs a measurement first.

**The first-frame stutter of a pan (new, from the 0.7.31 log)**
- Every scroll event outside a zoom does a full-window hit-test, and a hit-test
  inside a surfaced or far-parked tile promotes it, a reparent measured at ~5 ms
  per tile in August and ~9 ms in the 0.7.30 matrix (both Debug). Dylan's 0.7.31 log shows "hitTest promotes" climbing
  0 → 20 in eight minutes. In August this path read 0, so the planned intent gate
  (RS-7) was dropped. A pan that starts over a quiet tile may pay that cost in its
  first frame. Unmeasured.
- Far-parked tiles that come on screen return inside the camera step with no budget.
- Liveness promotions (a quiet agent starts streaming) are still allowed mid-gesture.

**Zoom**
- Geometry hold with full detail: hold the real geometry during the pinch, and show
  real pictures of the tiles (residency already makes them) instead of blank shells.
  Never built. Open problems: live tiles (streaming agents, terminals, browsers), the
  one bake at the end (~3 ms per tile), and rule 5's tension.
- Per-frame pixel rounding during slow zoom (borders and text shimmer). Never
  addressed in the app.
- Scoped redraw policy on full-viewport overlays; toast constraints; `isFlipped` getters.

**Launch and new areas**
- Zones load synchronously after the camera stops (settle 0.25 s + 0.2 s debounce),
  then lay out every installed tile. Never budgeted or sliced. Never uninstalled.

**Main thread under real load**
- Agent saves off main; streaming ingest O(history); gesture-aware transcript
  updates; observer churn.

**Measurement**
- A frame-time histogram with the worst frame and the first frame of every gesture,
  always on (proposed Aug 21 and Oct 24, never built).
- A frame budget that leaves room for macOS's own commit (proposed Aug 21, never adopted).
- Committing the motion harness and replaying a canvas shaped like Dylan's.
- A control run for the "host calibration" KNOWN-REDs.

---

## 8. Live recording, 2026-10-24 14:02 (0.7.31, Dylan panning and zooming)

`qa-runs/live-pan-recording/140200/`: a 60 s `sample` of production Array (pid 57329)
plus its own gesture and residency logs. `xtab.py` beside it splits main-thread
time by category.

- Gestures: two pans at frame p50 15–18 ms (one with p95 148 ms), then five
  gestures with camera p50 8.4–9.1 ms (zoom: the bounds-size cascade) at frame p50
  89–107 ms and p95 107–193 ms, about **10 frames a second**. Only 2–5 tiles were
  visible and 19 of 21 eligible tiles were pictures, so the cost was not the
  visible tiles.
- Main thread busy 18.3 s of 60 s; Array at 114% CPU. Split:
  - 27% CA display: layer contents redrawn at the new scale. SF Symbols outside the
    frozen canvas set (`CUINamedVectorGlyph`, 328), SVG images (192), image views
    (`_NSSimpleImageView updateLayer`, ~765), `NSViewGetTransformToAncestor`.
  - 19% CA commit: layer trees rebuilt (`_buildLayerTreeWithOwnLayerRequirement`,
    350) as bodies move in and out of the park; tracking areas (161).
  - 24% layout: AppKit layout passes plus `AgentTranscriptListView.layout()` (the
    sample labels it `AgentTranscriptTailItem.prepareForReuse`, a folded symbol).
  - 11% the camera step: `applyCamera`'s bounds-size write (1,344 samples).
  - About 6% in residency crossings (promote, demote, bake) spread across the above.
  - Background: context menu with sidebar rows (4.7%), companion sync (2.5%).
- Hit-test promotions climbed 128 → 149 in the minute, with `pointerResting`
  flapping: pointer movement keeps bringing tiles back.
- 1,702 "Conflicting constraints" faults in the minute (views hidden by the log).

## 9. Taking hidden views out of the tree (2026-12-07, parked)

Branch `array/zoom-hidden-views`. Not merged. Its witness,
`--canvas-zoom-step-cost-check`, is red.

**The idea.** A canvas zoom gives every layer a new `contentsScale`, and that alone
makes Core Animation redraw it, even when its view is hidden. Measured: 161 scale
changes per step on hidden layers, and 0 display requests. A view out of the tree
costs nothing. So the branch removes four kinds of hidden view and puts them back
when they show: the code block's "Streaming" label, its scrollers, the file tile's
reference and Vim labels, and the title bar's provider mark.

**The gain.** Offscreen, Debug, on top of visible rows, 3 interleaved pairs, load 5–8:

| | before | after | change |
|---|---|---|---|
| instructions per camera state | 286.8 M | 269.0 M | -6.2% |
| layer displays per step | 486 | 410 | -15.6% |
| hidden displays per step | 82.8 | 10.8 | -87% |

An earlier version that left the scrollers in saved 4.4%. The 6.2% was measured at
`1176b424d`, which had defect 1 below. It was not measured again after the scroller
was reworked. For scale: visible rows cut the same kind of work by 53%
(441.6 → 205.5 M) in its own run.

**The defects.**

1. **Long code lost its horizontal scroller.** `NSScrollView` forgets a scroller that
   is removed from its superview: `horizontalScroller` returns nil, and AppKit makes
   no new one while the axis stays on. Proven in a standalone probe. The last commit
   keeps the scroller and assigns it back.
2. **VoiceOver order.** `insertArrangedSubview` puts a returning label at its place on
   screen but last among the subviews, and the accessibility children follow the
   subviews. Proven in a standalone probe with the same kinds of view; the app check
   for it never got that far. Not fixed. In the probe, `addSubview(_:positioned:relativeTo:)`
   before the insert kept the order.
3. **The scroller differs from run to run. Cause unproven.** With the same renderer
   code, short code dropped its scroller in one run and kept it showing in the next.
   One guess: `CodeBlockScrollView.tile()` skips a retile during camera motion when its
   recorded sizes match, and the rework retiles without updating that record.

Also: at zoom 1.5 the Vim label differs from the old build after it rejoins, in 454
pixels by at most 2 of 255. The old build shows no difference. Too small to see. The
cause is unknown. Only one appearance was rendered.

**What would have to be true to try again.**

- Hidden views are a much larger share of zoom work than about 6% on top of visible
  rows, measured again at that time.
- The scrollers are left alone, or defect 3 is explained and the witness passes many
  runs in a row on one binary. Removing views AppKit manages itself caused defects 1
  and 3. The labels and the provider mark are our own views and are the safer part.
- The label order is fixed, and its check is seen red first, then green.
- The provider mark's check has passed. It sits after the failing steps and never ran
  on the last builds.
