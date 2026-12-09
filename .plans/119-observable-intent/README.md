# 119 — Observable intent: asks, not counts

Written 2026-12-07. Approved by Dylan the same day; built in slices (section 9, and
"As built" at the end). Evidence: [replay.md](replay.md),
which replays the lead's night of 2026-12-06/07 (session `f4264edc`).

## 1. The problem in plain words

The strip above a lead's composer reads like `0 of 6 · 3 running · 29 idle · 1 needs you`.
Dylan stopped looking at it, because none of the four parts tells him what is happening.

- **"0 of 6"** is a plan the lead typed. It moves only if the lead re-posts it.
  Last night the 03:02 re-post was *rejected* (comma-separated owners) and the lead
  never noticed. So from 00:07 to the next afternoon the strip showed the 00:07 plan.
  That covered a shipped Tip release.
- **"29 idle"** counts every live helper the lead ever started, across all its sessions.
  "Done" needs a report filed after the helper's last turn. Overnight, 75 of 138 helper
  turns ended without one, mostly short acknowledgements of the lead's own messages.
  So every helper that was ever messaged once more stays "idle". Nothing archives them.
- **"1 needs you"** adds up a lead decision, failed steps and failed helpers from the
  last 24 hours. The pill doesn't say which one it is. At 11:53 it was a 08:17 decision
  that held three separate questions.
- **Nothing says what anything is for.** `array_delegate` carries a title, a task and
  a contract, but the strip reads none of them. Helper names also drift away from
  the delegate title: 14 of 22 overnight helpers were renamed from their brief, so
  "Combine and test tonight's build" showed as "Read first RELEASE step 1".

The root cause is not the UI. **The lead's intent never exists as data.** It lives only
in chat text. The app knows that children exist and whether each is mid-turn. It can count
them, but it can't say why they exist.

## 2. The model

An **ask** is something Dylan asked for: a question, a fix, a release, a preview build,
or "what did we do last night". Each ask has three parts:

- an **intent**, which the lead states and Dylan can correct
- **work**: the assignments given to helpers for it
- **evidence**: reports, commits, checks and builds

### What the replay changed in the direction

Three findings from the replay reshape the brief's direction.

1. **A message is not an ask.** Some messages hold several asks: the 00:05 message held
   three (sidebar switching, cleanup, compaction) and the 00:15 message held four. Other
   messages only amend an existing ask: the zoom/pan ask took three (23:46, 00:15, 00:26).
   - A user message **anchors** a *provisional* ask.
   - The lead's intent statement can split it into several asks or merge it into an open one.
2. **A helper is not tied to one ask; an assignment is.** Helper 20F6B950 did six jobs
   for three asks. The reviewer 902AA0FE reviewed work for five asks. EAB766A5 was
   started on 4 December and given new work overnight. The lead brief says
   "Follow up with an existing helper via array_message_agent instead of delegating again",
   so this is the intended pattern, not a quirk.
   - The link is therefore per **assignment**: one `array_delegate`, or one
     `array_message_agent` that hands over new work.
3. **"The user turn being handled" misfiles about half the delegations.**
   - 8 of 26 delegations (night and morning) ran in turns Dylan did not start: a helper result,
     a task notification, or the lead's own scheduled 03:00 prompt.
   - 6 more ran in the turn answering "I'm going to bed, max 8 Claude agents", which
     is about staffing, not a request for work.
   - The turn is only a default. `retryOf` and an explicit `askId` take precedence over it.

### Records

| Record | Fields | Persisted | One writer |
|---|---|---|---|
| **Ask** | `id`; `leadId`; `openedAt`; `anchors`: the user sends that opened or amended it (companion task / run-ledger submission ids, not text); `words`: Dylan's first ~200 characters, local only and prompt-tainted, like `displayNameSource.prompt`; `intent?`: `understood`, `doing` (1–4 lines), `doneWhen`, `statedAt`; `correction?`: Dylan's correction, `at`; `decision?`: `question`, `options`; `closed?`: `done` / `notMet(reason)` / `dropped` / `mergedInto(id)`, `at`, `by` (`lead`, `user` or `rule`) | `Application Support/<channel>/lead-asks/<leadId>.json` via `AtomicWriter`. Separate from `AgentRecord`, because it grows per message and agent records are rewritten often. Bounded: every open ask plus the last 50 closed. | `AgentSupervisor+LeadAsks` on the main actor. It is the only code that mutates asks, and every API op and host seam calls into it. |
| **Assignment** | `id`; `askId`; `helperId`; `title`: the lead's delegate title, never the namer's; `source`: `delegate(requestId)` or `message(handle)`; `startedAt`; `retryOf?`; `reportedAt?`; `ended?` | Inside the same file, under its ask | Same writer |
| **Evidence** | Not stored. Read at display time from the helper's `lastReport` (checks, `commandEvidence`), the run ledger's `helperEvidence` rows (files, base), and `worktreeBranch` commits | Existing stores | Existing writers |

**State is never stored. It is derived from facts each time it is read** (section 3).
Only the lead's or Dylan's explicit choices are stored: intent, decision, close, merge.

### Relation to the two ledgers that already exist

Both existing ledgers have a "task". Neither one is an ask.

- **`ManagedRunLedger`** (`App/ManagedRunLedger.swift`):
  - A task opens on a user submission. A later submission while it is open **joins it**.
  - The task closes only when the lead's turn ends with no helper part open.
  - Overnight, helpers were always open, so the whole night is one task. That suits
    usage accounting, and it is the wrong grain for asks.
- **`CompanionTaskLedger`** (Core; commit 982d241e2, HOST-01…07):
  - It keeps one task per accepted user send, and helper runs bind to their parent's run.
  - It is always on, persisted, and owns the "one alert per finished task" rules
    (T-01…T-07).
  - It is the right **anchor**: an ask's `anchors` are companion task ids.
  - It cannot be the ask itself, because it has no intent, can't split or merge, and
    closes as soon as its runs settle.

## 3. Deriving state

An ask is in one of four states: **working**, **needs you**, **paused** or **done**.
There is no "idle". Each state is shown with one live line.

Facts used:

- **Turn:** `sidebarTurnSnapshot` mapped through `InboxState`, as `liveLeadPlanState` does today
- **Report:** `lastReport.filedAt` compared with the assignment's `startedAt` and the latest turn
- **Request:** a provider approval or input request
- **Usage:** `usagePauses[helper]`
- **Process:** `idleWaitingFact` (a child process still alive)
- **Stop:** the helper was stopped (`array_stop_agent`, Stop, or a usage stop)
- **Lead turn:** whether the lead is running, and when its turn ended

| State | Produced by (first match wins) | Live line |
|---|---|---|
| **needs you** | (a) the ask's `decision` is open; or (b) a helper on an open assignment has an approval or input request; or (c) an assignment failed (failed or runtime-error turn, a failing check in its report, or a "blocked" report), the lead has since **ended a turn** and has added no new assignment or decision for this ask | Names it: `Needs you: Stable 0.7.66 or keep on Tip?`, `Approve: helper wants to run git push`, `Compaction fix failed; nothing replaced it` |
| **working** | Any open assignment's helper turn is running; or the lead's turn is running and was started by a send anchored to this ask; or a helper has a live child process | The newest running assignment: its title and the helper's latest `array_status now`, else its latest tool line. Example: `Benchmark: pair 3 of 5 (Release)` |
| ↳ **waiting** (shown inside working) | Every open assignment is blocked by a fact Array can see: usage pause (with its date), paused queue, only a live child process (`waiting on lockf`), or a dependency the helper declared through `array_status` | `Waiting: Codex out of usage until Dec 10 02:37` |
| **paused** | The ask is open, no assignment is running, and every unreported assignment was stopped | `Paused 08:44 — 3 jobs unfinished` |
| **done** | (a) `closed` was set by the lead or by Dylan; or (b) **the rule**: every assignment has a report filed after it started; nothing is running or waiting; the lead has ended one turn after the last report without adding work or a decision. A question answered inline needs no assignment: the lead turn ends, so the ask is done | `Done 07:00 — Tip 0.7.66-tip live`, or `Ended, not met: zoom −52%, pan −49%; target was 50% late frames` |

Rules that come straight from the replay:

- **A turn that ends without a report does not reopen an assignment.** An assignment
  stays open from its start until its report. Short "Understood" turns after that change
  nothing. Only a new assignment reopens work.
- **A report ends one assignment, not the helper.** The helper is "free" when it has
  no open assignment on any ask.
- **`retryOf` inherits the ask**, and the superseded assignment folds into the
  replacement. It is not counted again.
- **A failure goes to the lead first.** It becomes "needs you" only once the lead has
  had a turn and done nothing about it (c). That replaces today's blunt 24-hour window.

## 4. Lifecycle and auto-archive

1. **Open (provisional).** Every accepted user send to a Managed lead opens an ask, at
   the same seam as `runLedger.submission` (`AgentSupervisor.swift` ~13630) and
   HOST-01. Its title is Dylan's words, shortened.
2. **Stated.** The lead's intent statement replaces the title and can do one of three things:
   - split the ask into several asks
   - merge it into an open ask (the send becomes an extra anchor)
   - close it as a plain reply ("answered")
3. **Corrected.** Dylan can edit the intent in the popover. The correction goes to the
   lead as an ordinary message quoting the ask. It is stored in `correction`, and the
   intent shows "corrected" until the lead restates it.
4. **Done or closed.** See the table above. A closed ask leaves the strip after
   2 minutes, or as soon as Dylan has seen it.
5. **Archive.** A helper with **no open assignment on any open ask** is archived
   (`archivedAt` set; the session and transcript are kept; it can be found in History).
   This happens when its last ask closes. A stopped helper shows as "paused" only while
   its ask is open. When the ask closes, it is archived too.
6. **Legacy helpers** (those started before asks existed) have no assignment.
   - They show once, under "Earlier work", with one action: archive all finished.
   - Nothing is archived without that click (question 2 below).

## 5. Surfaces

- **Strip** (replaces `candidates()` in `AgentLeadPlanView`). It shows open asks, most
  pressing first, and no counts:
  - Wide: `Needs you: Stable 0.7.66? · Zoom/pan: benchmark pair 3/5 · +2`
  - Narrow: the "needs you" item, otherwise the working one.
  - The orb pile shows the helpers on the shown ask, not every helper.
- **Popover** (`LeadPlanPopover`). One card per open ask, then the asks closed today:
  - Dylan's words
  - The intent, as "I understood… / Doing… / Done when…", with a Correct control
  - The assignments, each with its live line and helper orb (click to reveal)
  - Evidence: report summary, checks pass/fail, commits and branch, build/Tip ids
  - The decision chips (existing `options`) on the ask they belong to
- **Sidebar.** Helpers leave the roster once archived, so the list shrinks by itself.
  The lead's row says `2 asks open` or names its "needs you". This slots into the
  sidebar auto-tidy prototype (`array/sidebar-auto-tidy`, 44ddd481b), which needs
  exactly a "finished" fact to act on.
- **Phone.** One alert per **finished ask**, and one per "needs you" on an ask (below).

## 6. Lead behaviour and tools

- **Hook brief** (`ManagedLeadHookState.brief`). Replace "Plan first: 1–6 steps …
  post it with array_status and update it" with:
  "When a user message asks for something, state your intent with array_status `ask`:
  what you understood, what you're doing, and when it's done. Use one per distinct
  thing asked, or attach to an open ask. Answer questions directly; no ask is needed.
  Array tracks progress from your helpers; don't post progress."
- **`array_status`:**
  - New `ask` op: `{ askId?, understood, doing[], doneWhen, mergeInto?, close? (done | notMet + reason | dropped) }`.
    Without `askId`, it applies to the provisional ask of the send being handled.
    It returns the ask ids.
  - `needsYou` and `options` gain `askId`. A decision belongs to an ask.
  - `plan` is **removed**. In the transition, it is accepted and ignored, and the reply
    explains why. Today a rejected plan leaves the old one showing, which is worse than none.
  - `now` stays as the lead's own live line.
- **`array_delegate`:** new optional `askId`. The default chain is: `retryOf`'s ask,
  then the provisional ask of a user-started turn, then the lead's only open ask, then
  **unfiled**. Unfiled work is shown as such, never guessed. `title` becomes the
  assignment title and is never renamed.
- **`array_message_agent`:** new optional `assign: { title, askId? }`. That marks the
  message as new work and opens an assignment. Without it, the message is a follow-up
  inside the helper's current assignment. "Thanks", reviews returned for fixes, and
  "carry on" all stay inside it.
- **`array_stop_agent`:** unchanged. Stopping leaves the assignment open and paused.

## 7. Notification paths that change

All of this is **proposed**, not implemented. The map must be updated in the same
change that builds it.

- **T-05 / T-06** (hosted task completion and failure): for a Managed lead, one
  completion alert per **closed ask**, instead of one per settled companion task.
  A companion task that settles while its ask is still open stays quiet.
  Plain agents are unchanged.
- **T-04** (blocker alert): unchanged for provider requests. Add: an ask's `decision`
  alerts once, naming the ask.
- **MAC-01** (Dock count): count open asks in "needs you", instead of "a declared ask"
  per lead family.
- **MAC-11** (helper done sound): unchanged. Possibly a new MAC path for "ask done",
  using the "over to you" voice. Decide this when building slice 5.
- **MAC-15** (sidebar announcement): the announcement names the ask when a lead row
  changes state.
- **SUR-02 / SUR-03** (Live Activity): one per open ask, instead of one agent. That
  fixes the noted weakness that it "can end while others run".

## 8. Witnesses

Each witness must drive production paths. `fixture` means a fixture runner behind the
real supervisor.

| Leg | Drives | Asserts (outcome) |
|---|---|---|
| `--lead-ask-anchor-check` | The real send path into a Managed lead (`sendPrepared` → submission seam), then `array_delegate` through `WorkspaceAPIService` | The assignment's `askId` equals the ask that the send opened. A delegation in a helper-wake turn is linked by `retryOf`, otherwise it is unfiled. `title` survives the namer's rename |
| `--lead-ask-state-check` | The same supervisor: report, stop, usage pause, a failed turn followed by a lead turn | working → done; paused; a waiting line that names the usage date; needs you only after the lead's turn ends. An acknowledgement turn after a report does **not** reopen |
| `--lead-ask-replay-check` | The night of 2026-12-07 as a scripted fixture through production: 15 sends, 26 delegations, the work-bearing messages, 138 turn ends, 75 without a report, the stops and the pause | At each hour, the derived strip text matches the "new model" column of [replay.md](replay.md). **This is the leg that proves the design** |
| `--lead-ask-strip-check` | `AgentLeadPlanView`, offscreen, fed by `supervisor.leadAsks(for:)` and never by a constructed presentation | The text has no "idle" and no "N of M"; it names the ask and its live line; it renders in light and dark |
| `--lead-ask-archive-check` | The ask closes through the rule | The helper gets `archivedAt` and its session file still exists; a helper with another open assignment is not archived; the sidebar row is gone |
| CompanionTaskHost arm | The companion task batch with asks | One phone completion per closed ask; quiet while the ask is open (T-05/T-06 as changed) |

## 9. Build slices, smallest valuable first

1. **S1 — Asks from facts, no lead changes.**
   - Open a provisional ask per send.
   - Link delegations by turn and `retryOf`; the rest is unfiled.
   - Keep the delegate title.
   - The strip shows open asks and live lines, with no counts.
   - Witnesses: anchor, strip.
   - Value: the strip stops lying tonight. The replay shows it's still misfiled
     about half the time without S2.
2. **S2 — Intent.**
   - The `array_status ask` op, the hook brief, split and merge.
   - The popover intent card and Correct.
   - Remove `plan`.
3. **S3 — Done and archive.** The done rule, closed asks leaving the strip, auto-archive,
   and the "Earlier work" sweep. Witnesses: state, archive.
4. **S4 — Needs you and waits per ask.** Decisions scoped to an ask, rule (c) for
   failures, usage and process waits in the line.
5. **S5 — Reassignment.** `array_message_agent assign`, cross-ask reviewers, and
   `askId` on delegate. Witness: replay.
   - Added 2026-12-07: short agent ids. `array_message_agent` fails with "could not be
     decoded" for the 8-hex prefix tiles show, and `array_find_agent` finds nothing for
     one. Accept a unique prefix, or return an error naming the matching full ids.
6. **S6 — Alerts.** Phone and Mac paths (section 7), and the notification-paths map.

## 10. Decisions (Dylan, 2026-12-07)

1. Every message he sends to a lead opens an ask. The lead splits it, merges it, or
   closes it as answered.
2. A finished helper archives once its "done" line has been seen, or after 1 hour,
   whichever comes first. The one-time sweep of the ~29 leftovers needs one click;
   never sweep silently.
3. For Managed leads, one phone alert per finished ask replaces the per-task alerts.
   Plain agents keep today's alerts.

## 11. As built

### S1

Code: `AgentSupervisor+LeadAsks.swift`. Where it differs from sections 2–6, and why:

- **The ask id travels with the message.** A queued or steered message's queue item has
  the ask's id, so there is no separate `anchors` list yet. Cancelling the message
  withdraws the ask, and a queued message still finds its ask after a relaunch. S2 adds
  `anchors` when merging needs them.
- **A continuation keeps its ask.** When Array restarts a turn that ran out of usage or
  stalled, the work belongs to the ask that turn was answering. Turns started by a
  helper, an alert, a schedule or the CLI itself have no ask.
- **Not in the default chain yet:** "the lead's only open ask". Nothing closes an ask
  until S3, so "only open" would mean nothing.
- **Live line:** the helper's own `array_status`, else just the job's title. The plan
  said "else its latest tool line". That is a bare "Bash" or "Read" that changes several
  times a second and makes the strip's width jump.
- **The popover lists the asks already** (the plan had that in S2). Otherwise the strip's
  "+2" would lead to nothing. S2 adds the intent, Correct and evidence.
- **The posted plan no longer shows on the strip.** A lead with no ask yet and a posted
  plan shows the word "Plan", which opens it. S2 removes it.
- **Until S3 closes asks,** one with nothing left to do leaves the strip; the newest shows
  as "Last: …" so the popover stays reachable, for 24 hours.
- **A job that ends without a report** (its turn ended, it was stopped, or it failed) leaves
  the strip once the lead has ended a turn since, or after 24 hours. Until then it reads
  "no report yet". In the popover it stays as "Ended … no report", never Done. A helper that
  will go on by itself stays on the strip and says why: paused for usage, waiting on a
  background command, a queued message, or helpers of its own. Witness:
  `--lead-ask-ended-check`.
- **Until S5,** a reported helper that is messaged again shows as working while its turn
  runs, even for a short "thanks". Hiding it would hide real follow-up work.
- **A retry is a new attempt on the same ask**, whether it starts a new helper or continues
  the old one. A retry without a title keeps the old title.
- **A comment on a board card that Array delivers to a lead** also opens an ask, titled
  "Card: …". It is something Dylan wrote to that lead.

### S2

Code: `AgentSupervisor+LeadAsks.swift` (the statement), `WorkspaceAPIService+Reports.swift`
(`array_status ask`), the hook brief, `LeadPlanPopover.swift` (intent lines and Correct).
Witness: `--lead-ask-intent-check`. Where it differs from sections 4–6:

- **Split is implicit.** `ask` without `askId` states the message this turn answers. A
  second one in the same turn splits it: a new ask with the same words, anchored to the
  first. Delegations after a statement go to the ask stated last, so "state, delegate,
  state, delegate" files each job where it belongs without the lead naming ids. An
  explicit `askId` on `array_delegate` is still S5.
- **`now` stays required** on `array_status`, so the lead's own live line is always fresh.
- **`plan` is retired, not removed.** It is still accepted and stored, the reply says it is
  retired, and the brief no longer asks for it. It shows only for a lead that has no ask
  at all (old leads), behind the word "Plan". Removing it outright would break leads mid-run
  and four existing witnesses for no gain to Dylan.
- **Correct** puts `About "<ask>": ` in the composer. The next message that starts with it
  is recorded on that ask as its correction (shown as "You corrected: …") and its turn
  answers that ask; it opens no new ask. The lead stating the ask again clears it. While a
  correction is pending, a statement without `askId` restates that ask rather than splitting
  off a copy. Witness: `--lead-ask-intent-check`, which restates without `askId`.
- **The brief** (228 of 230 words) swaps "Plan first…" for the ask sentence.
- **An ask stays open while the lead works on its results.** From a helper's report until the
  lead ends a turn, the strip says "results are in" or "lead is on the results". It also
  stays while a background command of the lead's own runs. A report older than a day no longer
  counts, so a lead that is stopped, fails or is quit after a report cannot hold the line. Which ask a turn Dylan did not
  start is about is only used for this line, never to place a delegation.
- **A close never hides live work.** An ask the lead closes stays on the strip while any of
  its jobs is working or needs Dylan, and goes quiet when the last one settles. Its close
  shows in the popover meanwhile. Witness: `--lead-ask-intent-check`, which closes an ask
  while its benchmarks run.
- **A saved file this build can't read is moved aside**, not written over. Witness for both:
  `--lead-ask-results-check`.

### S3

Code: the S3 section of `AgentSupervisor+LeadAsks.swift`, run every 30 s with the helper
watchdog and when a lead's turn ends. Witnesses: `--lead-ask-state-check`,
`--lead-ask-archive-check`.

- **The rule's answer is stored** (`closed`, `by: rule`), so a later "Understood" turn does not
  reopen the ask. It closes an ask when every job is over, nothing of theirs or the lead's is
  still alive, the lead has no open question for Dylan, and the lead has ended a turn since
  the last report. With no jobs, the lead's own turn on that message must have completed. A
  queued message or a failed turn never counts.
- **Only a turn the lead completed counts**, here and for jobs without a report (S1). Quitting
  stops the lead and its helpers in any order, so a stopped lead's end time could make cut-off
  work look dealt with. Witness: the relaunch step of `--lead-ask-anchor-check`.
- **Done means every job reported.** If one never did, the ask closes as **Ended**, and that job
  reads "no report". Otherwise such a helper would keep its ask open, and itself in the
  sidebar, for good.
- **Strip.** A closed ask says Done, Ended, Not met or Dropped until it is seen, or for 2
  minutes. Then the strip goes. "Last: …" is gone.
- **Seen** means, after the close: Dylan visited the lead, opened its asks, or had its tile in
  active view for at least 10 seconds.
- **Helpers stay while any ask they worked on is open**, because the lead may send work back.
  After that they go to History once the close was seen, or after 1 hour. History is
  `close(agentID:)`: the transcript, session and checkout stay.
- **Never archived by itself:** a helper with a tile on the canvas, one that is paused, queued
  or waiting on a process, and one Dylan brought back, until it gets a new job.
- **An archived helper is hidden under its live lead.** The sidebar used to draw a helper
  wherever its lead was, so archiving alone changed nothing. Search and the asks list still
  find it, and a message to it brings it back. The lead's "N done" line counts only the
  helpers still listed. This also hides helpers archived by hand before this change.
- **Earlier work.** Helpers from before asks are one row in the list with an Archive button.
  Nothing archives them without that click. The strip says "Earlier work" when there is
  nothing else to say.
- **A failing check inside a report does not block Done**, because reports often list RED runs
  on purpose. Revisit in S4.

### S4

Code: the S4 parts of `AgentSupervisor+LeadAsks.swift`, `array_status askId`, and the question
rows in `LeadPlanPopover.swift`. Witness: `--lead-ask-needs-you-check`.

- **A question belongs to one ask**: the one named by `askId`, the one the turn answers or works
  on, or the only open one. Otherwise it stays with the lead, as before. While it is open, the
  rule does not close its ask.
- **It goes** when Dylan answers with its chip, or when the lead posts a status on that ask
  without `needsYou`, restates it, or closes it. A status about another ask leaves it alone.
- **A typed answer opens its own ask**, because Array can't tell what it answers. The lead merges
  it, which settles the question. Every status reply lists the questions still open, so the lead
  sees the ones it forgot.
- **Rule (c), failures.** A failed job is "with the lead" until the lead completes a turn. If
  nothing on that ask started after the failure, it then needs Dylan for a day, and the rule does
  not close the ask. This replaces S3's Ended for such a job.
- **A failing check in a report is not a failure.** Reports list RED runs on purpose. The report
  ends the job.
- **Waits are named**: "Codex out of usage until …", "waiting on swift build".
- **Not built:** a "paused" state for stopped jobs, and waits a helper declares itself.
- **Unchanged after S6 too:** the Dock count and the sidebar still read the lead's latest status,
  so they know of one question at a time. The phone waits for the ask (S6). Helpers from before asks keep the old failure
  rule.

### S5

Code: `askId` and `assign` in the delegation contracts and `WorkspaceAPIService+Delegation.swift`,
`AgentIDPrefix` (core), the job hand-over in `AgentSupervisor+LeadAsks.swift`. Witnesses:
`--lead-ask-replay-check`, and the id-prefix arm of the CoreChecks agents contract.

- **`array_delegate askId`** files the work on that open ask. A wrong, closed or foreign id is
  refused before any helper exists, and the refusal lists the open asks. A merged ask files into
  the one it joined.
- **The default chain gains "the lead's only open ask"**, now that S3 closes asks. Work that
  still lands nowhere is unfiled, and the delegate reply says so and lists the open asks.
- **`array_message_agent assign: {title, askId?}`** gives the lead's own helper a new job. Only
  for a helper the lead created, so archiving never reaches an agent Dylan started.
- **New work ends the helper's earlier job, on every ask.** The job keeps the report it had,
  or reads "moved to other work, no report". Its ask no longer follows the helper, so a reviewer
  working for five asks leaves each one done as it moves on.
- **Refused while the helper's current job has not reported** (it is running or has messages
  queued). There is one `lastReport` per helper, so a report arriving after the hand-over would
  be filed under the new job. The refusal says to send a follow-up, or to wait for the report.
- **A follow-up without `assign` still shows the job working while it runs.** Review fixes are
  real work, and Array can't tell them from a "thanks".
- **Short ids.** `agentId` and `agentIds` accept any start of an id of 4 or more hex digits,
  including the 8 a tile shows. It resolves only among agents the caller may message, so
  neither a match nor a refusal names one out of reach. Several matches are refused with their
  full ids. `array_find_agent` ranks an id prefix just below an exact id.
- **The replay witness is cut down.** It drives the hours where filing went wrong (two asks in
  one message, the bedtime staffing turn, a turn Dylan did not start, a reviewer across two asks,
  the 11:53 strip) through production, not all 138 turn ends of the night. Scheduled prompts,
  stops, the usage pause and "Paused" are not replayed; S1 to S4's own witnesses cover what was
  built of them.

### S6

Code: `CompanionTaskLedger.holdOpen`, the S6 part of `AgentSupervisor+LeadAsks.swift`, and HOST-08 in
`docs/internals/notification-paths.md`. Witnesses: `--lead-ask-phone-check`, and the hold arm of
`--companion-task-ledger-check`.

- **One phone alert per finished ask, built on the Mac alone.** The relay already keeps quiet
  about a task whose membership is incomplete. A lead's turn records its task on the ask it
  answers, and that task stays incomplete while the ask is open. When the ask closes as done,
  not met or ended, the task is released and the relay decides once: "Task finished", or "Task
  failed" if a run in it failed. No relay change, so it works with the relay already deployed.
- **Only once the ask has settled.** A closed ask's task stays held while any of its jobs is
  working or needs Dylan, the strip's test, and is released when the last one settles. So a lead
  that closes an ask while a helper runs or asks Dylan something sends no early "finished".
  A helper from an earlier turn counts, though its run is in another task. The ledger keeps which
  lead such a task waits for (`settlingFor`), so a relaunch re-checks only those, once, and the
  re-check only releases. Witness: the three scenarios of `--lead-ask-phone-check`.
- **Quiet for good:** a dropped ask, and a lead turn that answers no ask (a helper's result, an
  alert). What such a turn does reaches Dylan through the ask it works for. A merged ask follows
  the one it joined.
- **Unchanged:** provider approvals and questions (T-04) still alert while held. Plain agents and
  helpers messaged directly keep today's per-task alerts.
- **Not built, and why.** The Dock count (MAC-01), the sidebar announcement (MAC-15) and one Live
  Activity per ask (SUR-02/03) still read the lead's latest status. None has a witness this bench
  can drive, and a notification change ships only with one. Also not built: the alert names the
  task ("Task finished"), not the ask; an ask's question does not reach the phone; and a failure
  that needs Dylan (S4 rule c) no longer alerts the phone until its ask closes, because the task is
  held. The Mac shows it.
- **Two messages on one task:** a message queued behind a running turn joins that turn's task, so
  the task waits for both asks to close.
- **One ask, one "finished" (review S4).** A correction, a chip answer, a queued message and a
  merged ask each add a task to the ask. Only one of them speaks: the newest the phone can hear
  (`phoneTask`, kept once told). The others stay held, so they are quiet for good.
- **A failed lead turn still reaches the phone (review S5).** If the asks it serves have no job
  still going, its task is released at once and says "failed". The ask stays open; a later task
  finishes it, once. A failure while a helper still works stays quiet: the helper's result goes on.

### S3 to S6 review, part 1

- **One rule for History: `isSettledHelper`.** The 30 s sweep, the "Earlier work" button and
  the archive action all go through `archiveLeadHelper`, which refuses a helper that is running,
  needs Dylan, failed, was stopped or cut off, has a scheduled wakeup or queued messages, or is a
  CLI's own subagent. "Earlier work" lists only helpers Array runs itself.
- **A lead's wakeup keeps its ask open.** `wakeupRequest` records the wakeup on the ask the lead
  is working on; the ask shows "lead checks back <time>" and closes only after the woken turn.
- **Cut-off and stopped work** ends after a lead turn about its ask, or after a day; an
  unrelated turn no longer ends it.
- **Taking back a chip answer** restores the ask's question (`followUp`); nothing deletes the ask.
  A chip answer is the whole message or is followed by punctuation, so "Now look at pan" after
  "No" is a new ask.
- **Records.** The file is version 2. Ended is written as Not met plus `endedByRule`, which
  0.7.68 reads as Not met. A 0.7.68 file loads: inline answers close their questions, and a
  jobless stopped or failed ask ends after a day. The 100-ask cap drops only closed asks.
- **Declined:** an archived helper with a question is not forced back onto the strip (it cannot
  be archived now); per-helper saves are not batched; the "Seen" nit.

### S3 to S6 review, part 2

- **An old report does not cover later work.** A follow-up sent without `assign` that failed or was
  cut off reopens the job, so the ask cannot close as Done on the earlier report. The rule also
  waits while a helper's result has not reached the lead.
- **Lead turns that results start count for the phone.** Their tasks join the open asks they are
  about. A Done ask speaks through a task without a failure in it when there is one.
- **A helper stays while one below it needs Dylan or is unfinished.**

### Strip width: one pill

Dylan liked the strip but not its width: two questions filled the row and were still cut off.

- **One short pill** with the most urgent state: needs you, failed, results in, working, waiting.
  Two or more add the count ("2 need you"). At most one quiet count follows ("3 working").
- **This replaces "no counts" from section 5**, for what is open only. Helpers are never
  tallied. Work on no ask counts per job, and each question counts, also two on one ask.
- **The sentences** are in the tooltip, the accessibility label and the popover.
- Witness: `--lead-ask-strip-check`; a question over a failure in `--lead-ask-needs-you-check`.

### Left over from the S1 review

- **Slash and skill commands open no ask**, so what they delegate is Unfiled.
- **Two ways to hide live work:** retrying a helper that still runs takes its old job off the
  list, and a reported helper whose own helper still runs reads Done.
- **A message that never reaches the model can leave an ask:** a held one refused at release or
  lost in a relaunch. It shows as settled for up to 24 hours.
