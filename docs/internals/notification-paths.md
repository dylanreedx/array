# Notification paths

Maintained contract and source inventory. Last audited: 2026-12-08 (HOST-08: a Managed lead's task waits for its ask and for that ask's live work, `.plans/119` S6; earlier: 2026-11-23, Mac sound defaults and Settings pane, MAC-03…06; earlier: usage pauses MAC-15, helper delivery, character sounds MAC-10…13).

Every Array-owned agent notification needs a stable path ID and an explicit
trigger → policy → recipient → delivery surface → tap/action → outcome chain.
Silence, suppression and failure are outcomes and must be mapped too. Changes
to any edge update this document in the same change. Unclassified paths are
release blockers. See the repository AGENTS.md rule.

This map distinguishes source coverage, offline witnessed behavior and device behavior. Current
behavior and proposed behavior below are deliberately separate. There is no
device exhaustiveness proof. `scripts/check-notification-map.py --self-test`
checks the owned sender census in `notification-senders.json` and mapped hosted
decision IDs. RelayCoreChecks exercises every hosted decision path and actual
requests through an injected APNs transport. The targeted matrix command is
`scripts/run-matrix.sh --notifications`. The census is a structural tripwire for
known APIs; it does not prove behavior or detect arbitrary new/dynamic APIs.

Scope: phone pushes, notification actions, badge/widget/Live Activity updates,
Mac agent attention banners/badges/sounds and CLI update banners, plus diagnostic
senders. Framework NotificationCenter/LSP/JSON-RPC messages are internal buses,
not user notification paths. Ordinary workspace error/status notices and command
error beeps remain local UI feedback: they do not authorize a phone notification.
External CLIs, arbitrary shell commands and OS-generated notices are outside
Array's owned senders; a new official integration must enter this inventory.

## Current production graph

```mermaid
flowchart TD
    A[Pi / Claude / Codex runtime event] --> B[Tile ingest / recordManagedActivity]
    B --> C[Safe activity draft + activity snapshot]
    B --> S[Mac signal reducer]
    C --> M[Mac attention count / dock badge]
    M --> L[Background 0 to positive: local banner]
    C --> D[Debounced desktop companion publication]
    E[Startup / pairing / manual / canvas publication] --> D
    D --> F[Relay persists sync.message + fanout]
    F --> G[Known activity envelope / newest event of selected agent]
    G --> H{Ordered classifier}
    H --> I[N1 approval / N2 input / N4 failed / N3 done]
    H --> Q[Other state: no alert]
    I --> J[Registered phone APNs alert token]
    G --> K[Widget / Live Activity token variants]
    F --> P[iOS foreground polling / projection]
    P --> W[Local widget cache + badge + Live Activity]
    J --> N{Persistent per-device alert claim}
    N -->|new| R[Apple acceptance / failure]
    N -->|already accepted or in flight| U[Deduplicated]
    K --> R
    R --> T[Phone presentation / tap / action]
    S --> V[Mac awareness visuals + optional sound]
```

Important: the current relay selects one agent from known activity wrappers;
it reads the newest event of that agent's canonical recent ring. It does not
derive a truthful whole-workspace aggregate or compare with its previous state.
Already accepted source-event identities are now persistently deduplicated per
alert recipient. A publication trigger is not itself proof of a new event or
that the entire task has finished.

## Source entry points and publication paths

| ID | Trigger | Processing and destination | Coverage / limitation |
| --- | --- | --- | --- |
| SRC-01 | Managed turn starts/completes/fails/interruption/cancellation | ManagedAgentActivityBridge → activity draft → desktop publication | Common provider-neutral path; runId currently nil |
| SRC-02 | Tool starts/completes/fails; runtime error | Safe generic activity draft → same publication | Hosted classification uses status/outcome, not tool significance; raw errors excluded |
| SRC-03 | Approval request opens/resolves | Draft includes request ID → same publication | Resolved events still contain request ID; hosted classifier has no resolution-aware suppression |
| SRC-04 | Git push/merge semantic signal, child spawned, settled compaction event | Safe activity milestone → same publication | No dedicated hosted category; a selected stale done/attention status can still trigger |
| SRC-05 | Content delta, token/context telemetry, session-state event, user-input requested/resolved; in-progress compaction | Bridge returns nil | No rich draft from this bridge; other snapshot/status producers can still represent a status. User-input events do reach Mac signal reducer |
| SRC-06 | Observed terminal/session status and registry-wide activity rebuild | Activity snapshot and Mac attention projection | Includes terminal sessions; must distinguish managed agents from shells |
| PUB-01 | Rich managed activity draft | Installed app: trailing 0.5 s; source: bounded 0.5 s companion publication | Legacy activity drafts remain tile-ingest dependent; source authoritative headless task producer is HOST-01…06 |
| PUB-02 | Startup, pairing change, explicit/manual sync | Companion snapshot publication | A replayed terminal row can classify again |
| PUB-03 | Canvas persistence/change | Debounced spatial publication (1 s) | Spatial payload is excluded: only activity envelopes are notification candidates |
| PUB-04 | Authenticated HTTP POST /v2/events or WebSocket publish | Current source: event plus eligible alert intents commit together → fanout → sender wake; recovery worker also drains alerts. v15 deployed sender still uses detached delivery without outbox | Both entry points reach same sender; GET replay does not itself invoke sender |
| PUB-05 | Invalid payload/auth, decoded event >8 MiB, HTTP body >24 MiB, non-sync.message, no known activity envelope/event, unknown activity wrapper | Rejection or no system-surface projection; size rejection logs only reason/byte bounds | No APNs request; rejected publish does not advance cursor. HTTP ingress is bounded before decoding. No arbitrary traversal of transcript/spatial payloads |

PUB-04 retention: latest spatial bootstrap plus up to 2,000 ordinary events,
bounded to a newest suffix of 16 MiB per instance. Existing Mac activity snapshots
are ordinary events. Size/count pruning is silent and does not send notifications;
GET replay itself never sends a push. Payloads up to 8 MiB can publish, including
existing Macs that previously received `payloadTooLarge` above 512 KiB. This is a
bounded compatibility fix; arbitrary event clients still need cursor-gap recovery.

The no-progress watchdog's lead message is an internal agent message too, so it
has no path ID: it adds no Mac banner, sound, badge, phone push, widget or Live
Activity sender. It is recorded here because its flag also heads a helper's
**SRC-01** wake (`finished: needs you: …`). Its switch, Settings ▸ Agents ▸
Managed mode ▸ "Tell the lead only when a helper is stuck"
(`agents.managedMode.stallAlerts`), is off by default.
- Off (unchanged): one message after 10 minutes without progress, whatever the
  helper is doing, including during a long build. A pending or queued message is
  withdrawn when the helper finishes, fails or is stopped.
- On: quiet is always measured from the helper's last progress, checked every
  30 seconds; a flap between waiting and stalled does not restart it.
- On, stalled (in a turn, nothing it started this turn running, no tool call
  open, a harness whose model streams while it reasons): one message once it
  has gone 3 minutes without progress ("is stalled: no progress since HH:mm
  (N min)"); the flag reads `stalled, no progress for N min`.
- On, waiting on a process it started this turn or on an open tool call: quiet
  until 30 minutes without progress, then one message, "is still waiting on a
  process it started (cmd) | a tool call (Tool) for N min", naming only the
  command's first word or the tool's name; the flag reads `still waiting on a
  process | a tool call for N min`. A process from an earlier turn holds nothing.
- On, waiting on its own helper (an Array sub-helper or a provider subagent in
  a turn): quiet; the sub-helper's own state speaks. A sub-helper's message
  goes past every ancestor in a turn waiting on that chain to the first one
  free to read it, in practice the top lead, and names the helper it belongs
  to. One message for the chain, not one per level.
- On, busy (starting, queued, compacting, waiting out a provider retry), on a
  harness whose model reasons silently (Codex, Pi), or blocked on a request:
  the 10-minute message, as when off. Never the stall message.
- On, withdrawn: a message still in the lead's queue leaves it when the helper
  makes any progress, finishes or is stopped. A message already delivered to
  an idle lead's new turn cannot be withdrawn. A withdraw stays withdrawn when
  another message joins the lead's queue before it reaches the store, and when
  it lands while the message itself is still being queued (then the message is
  cancelled as it lands). Terminal-helper withdrawal applies with the switch
  either on or off; progress withdrawal remains specific to the on policy.
- Every case: one message per quiet episode, re-armed only by the helper's
  progress; sent on the existing agent-message path (queued behind a running
  lead turn, a new turn for an idle lead, nothing to a gone lead). The helper
  is never messaged, stopped or restarted.
Witnesses: `--helper-liveness-check` (the real switch both ways; with it off the
lead's stream equals a run with classification inert) and `--helper-watchdog-check`
(off).

The idle waker batches finished background commands into one internal prompt
for the same idle agent. The prompt reports each command, elapsed time and
that the exit status is unknown. An eligible wake enters the normal managed
turn path (**SRC-01**). Busy or held agents and CLI-owned background work
stay quiet. GUI processes handed off to LaunchServices stay out of the agent's
job list. A job whose root stays alive after losing attribution also stays
quiet. A Claude CLI's own stdin-fed helpers (its `git fsmonitor--daemon`, stdio
MCP servers) are never jobs, and an Array the agent launched drops the agent's
tag at startup, so its tmux server never wakes the agent. The witnesses are
`--idle-waker-check`, `--agent-idle-waker-open-app-check` and CoreChecks
`--agent-process-tracking-check`.

The stale board task nudge (`BoardUpkeep`, 2026-11-23) is an internal agent
message too, so it has no path ID: it adds no Mac banner, sound, badge, phone
push, widget or Live Activity sender, and Settings has no switch for it.
- Trigger: a sweep every 5 minutes (and after each helper run ends) finds a
  task in a working column (between a board's first and last column) whose
  assignees are all not working, and nothing has touched it for 20 minutes
  (every assignee finished, stopped or gone) or 4 hours (otherwise). A task
  with no assignee is the user's and never stale.
- Recipient: the assignee's parent (its lead), or the lead that delegated the
  task with `cardId` when the helper is gone. An assignee with no lead gets the
  quiet "Stale" mark on the board tile and no message.
- Delivery: one message per stale episode, on the existing agent-message path
  (queued behind a running lead turn, a new turn for an idle lead), sent as the
  helper. A task touched again and gone stale again is a new episode. The
  record of sent nudges is in memory, so a relaunch may send one more for a
  task still stale. A refused send is retried at the next sweep.
- Quiet outcomes: inside the grace period, a working assignee, no lead, or
  a gone lead send nothing. Array never moves the task, and never to Done.
Witness: `--board-upkeep-check` (one nudge per stale card across two sweeps,
nothing inside the grace period, the tile's stale mark).

Agent notes (2026-11-25) are `array_message_agent` calls that start no turn, so
they have no path ID: no Mac banner, sound, badge, phone push, widget or Live
Activity sender, and no turn-end alert, because no turn runs.
- Trigger: an `agent.message` whose recipient is not the sender's own helper
  (or a helper's helper), without `wake: true`. The sender's parent, a sibling
  and an unrelated agent all get notes. A message down to the sender's own
  helper, and `wake: true` to anyone, wake as before.
- Delivery: one durable helper note in the recipient's queue, shown at once in
  its tile's queue rail. It joins the recipient's running or next turn at a
  tool call, or rides along with the next helper result it receives, and is
  then gone. Notes alone never start a turn. The sender's result is
  `delivery: note` with a `noteReason` telling it to pass `wake: true` only if
  the recipient must act now.
- Unchanged: internal agent messages on this page (helper completion, the
  watchdog, board upkeep), `array_report`, held/paused queues and idempotency.
Witness: `--agent-message-note-check` (no turn on an idle lead or peer, in the
tile, in the next turn once, `wake: true` and down-messages still wake).

Helper completion wakes (0.7.41) are internal agent messages, using the existing
supervisor send/composer queue. They add no direct Mac banner, sound, badge,
phone push, widget or Live Activity sender. The per-lead setting that once disabled
this path is removed in 0.7.44 (one channel per recipient, below). A refused
lead send remains pending for another flush rather than creating a user alert.
The no-progress watchdog remains independent. Under **SRC-01**, a sweep
withdraws pending and queued watchdog alerts when a helper is no longer working
or waiting for action, including failed and completed turns, with
`agents.managedMode.stallAlerts` either on or off. It also cancels an alert that
is still being queued when the terminal state arrives. Withdrawal is
witnessed by `--helper-watchdog-check`; a lead receives no stale queued warning.
Under **SRC-01**, the stored
helper-wake message uses plain lines: helper status, summary, findings, nonpassing
checks and unobserved/failed/stale command evidence, next step and details path.
Passing checks and observed command evidence stay out of the wake; the structured
report remains on the record and result file. Idle sends and busy composer queues
use that same text, without a batch heading. `--helper-completion-check` witnesses
the model prompt, delivered cards, queue preview and all three offline session
readers; there is no new notification sender or recipient policy. **SRC-01**
completion batches carry independently attributed helper envelopes together in
one lead prompt; each result becomes its own existing transcript card. The
busy preview names the helper count rather than claiming the first helper
sent every result. Single-result wakes retain their existing attribution.
Rejected admission retains the whole batch for retry; a collect-channel
recipient (0.7.44) is never woken. Recipient selection and OS alert suppression
remain as described here; a released transcript has the settlement rules below.

For **SRC-01**, an accepted helper turn records its runner generation and the
last assistant entry before its own output (the reply floor). Its completion
retains that identity, its turn-end subscription cutoff and its captured report.
Only an assistant entry after the floor supplies its final reply; a turn with no
reply carries no `finalText`. Without an owned report, its wake says
`(no reply this turn)`. When an idle
transcript was released, the floor, events and completion join the same reload
FIFO: the completion captures its reply after its own events, before later
turns' events. Subscriptions accepted after its cutoff belong to a later turn;
a later report cannot replace this completion's report.

A helper completion waiting on a released transcript has a 20-second local
settlement deadline. If the archive has not been successfully reloaded by then,
a would-be successful completion settles as an explicit failure naming the
unavailable transcript, with no final reply; it never substitutes the previous
answer. Successful reload and deadline settlement share
one local completion guard, so recovery after that failure does not settle it
again. A pending wake refresh uses only the still-current generation's captured
reply or same-turn late report. These are local settlement/attribution rules,
not an exactly-once transport or model-consumption guarantee; the recoverable
delivery limits below still apply. The bound does not drain a failed reload's
queued writes: that FIFO remains unbounded under continued work. Bounded admission
or durable overflow is proposed work, not implemented recovery.

An already held B is protected as soon as C is accepted, before C's first
provider event; B cannot release into C's startup. C's eventual completion
supersedes the hold and decides the still-pending B subscriptions together with
C's, using C's outcome, reply, report and identity under the existing hold policy.
A report filed between turns can update a genuine hold before releasing it.
An old B completion merely delayed by reload settles under B's captured scope;
it does not inherit C's background-work hold. These internal messages add no OS
sender, recipient surface or tap action. Offline behavioral witnesses:
`--transcript-retention-check` (`TranscriptRetentionDeliveryChecks`: reload,
read failure/deadline, no-output turns, reply/report/subscription ownership,
held startup and late reports, receipt generations and visit anchors) and
`--helper-completion-check` (holds, queue custody and wake refresh).

For **SRC-01**, each helper runner
turn plus authenticated recipient has a persistent delivery record in the
recipient's `.array/spawn-results/.deliveries/`. Result couriers retain its
identity and committed delivery mark. All collection, including legacy Pi
explicit/discovered handles, goes through the recipient-authenticated host;
Pi reads directory metadata for discovery, never courier bodies for authority.
A lead reads only the records named for it, so another lead's unreadable record
(for example one written by a different app version) cannot stall this lead's
wakes or turn its lookups into `outcome_unknown`; `--agent-report-contract-check`
witnesses it.

Collection first creates a 30-second offer, not a delivered mark. The same
lookup request replays its persisted snapshot after a lost response; another
lookup gets `delivery_pending` until acknowledgment or lease expiry. MCP and
Pi acknowledge client custody before returning the report. After acknowledgment,
normal collection returns `already_delivered` and a one-line pointer; its
`deliveryReceipt` permits explicit recovery through `operation.get`, including
when the client died before the model saw the answer. Unacknowledged offers
expire and permit collection or wake retry. Other recipients/turns are independent.
Storage errors return retryable errors and never imply delivery. The durable API message-result journal uses this same offer/acknowledgment/receipt protocol, so collection-first and wake-first cannot bypass each other.

Wake batching uses a durable outbox and a stable queue occurrence id. A staging
record is not delivered: commit follows the existing throwing durable queue
admission, and queue release follows commit. Queue/storage failures retain the
outbox for retry. Relaunch reuses the staged occurrence and releases committed
queue entries; it does not create a second queue row. This is recoverable delivery
with replay, not distributed exactly-once consumption: a consumer crash before
ack can allow a later duplicate; after ack but before model consumption, recovery
requires the receipt from the compact pointer. No transport proves that a model
consumed stdout. No additional user alert is sent for these quiet/error outcomes.

`--helper-completion-check` covers delivery order, a never-waiting recipient,
expired/interrupted collection, journal and queue write failures, restart between
queue persistence and commit, host authentication, and dropped lookup replies in
actual Pi/MCP clients. Before queue admission, a still-current generation's
report is refreshed (fixture: +6 seconds). Output arriving after that durable
admission still misses the earlier wake (fixture: +16 logical seconds); recovering
such late output requires another delivery policy and is outside this interim fix.

For **SRC-01** (0.7.44), helper results reach each recipient by exactly ONE
channel, chosen by capability (`AgentSupervisor.resultDelivery(for:)`,
`WorkspaceResultDelivery`), never by provider or mode. **Push**: an agent Array
runs (`capabilities.locallyManaged`; Claude Code, Codex or Pi, Free or Managed)
receives every result by delivery: a wake when idle, or joining its running turn
at a tool boundary. It is offered no `wait_agents` (the MCP server lists and
serves none when its environment carries `ARRAY_WORKSPACE_RESULT_DELIVERY=push`,
the default; the bundled Pi extension registers only `spawn_agent`; the Pi role
allowlist omits it), and `operation.get` hands it no body or lease before
delivery (`delivery_pending`), only the compact pointer after. **Collect**: an
agent Array cannot start a turn in collects with `wait_agents` and is never
woken. The per-lead "Wake me when helpers finish" switch is removed: switching
off a push recipient's only channel would lose every result. Tool, MCP and brief
text say: delegate, end your turn, results arrive by themselves.

Only action starts a lead turn. A completed turn with a report, a failure or
interruption, a helper that declared `needsYou` or tripped the watchdog, and a
turn after which nothing will resume the helper all deliver. A turn that ends
while its runner reports background work (`hasBackgroundWork` or
`hasRunningSubagents`) and files no report is progress: its wake, its
message-subscription settlement and its spawn-result write are held together, so
collection keeps reading `spawned` and a lead that reached the helper only by
`array_message_agent` keeps its subscription for the real result. The helper's
next turn end decides again (a turn answering a message sent after the hold is
never held). No result may be lost, so every hold ends: session exit, reap, Stop,
CLI retirement, a report filed between turns, or background work gone for 30 s
(`heldBackgroundGrace`) with no new turn releases it as it stands; and 10 minutes
after the first hold (`heldHelperCompletionCap`, on the helper-completion clock)
ONE result is delivered, headed `ended its turn with background work still
running` and carrying the helper's last message (a dev-server helper that
answers in prose without a report). Each hold is a durable delivery record
flagged `held`: the holding process skips it during recovery and delivers it on
release; a relaunch, which holds nothing, replays its record through the
recoverable delivery path above. A completed
turn without a report is headed `<name> finished: ended its turn without filing a
report`; a same-turn report refreshed before admission restores `succeeded`. A
helper note left in a queue does not keep a relaunched lead's queue paused.

Round 3 of the same change (0.7.44). A lead that is itself a helper counts its
own Array helpers as background work: while any is running or held, or one of
their results is batched, queued or in custody, its "waiting" turn end is held
under the same release rules and cap. A helper that ends its turn blocked or
asking (a declared `needsYou`, a watchdog flag, or a report with a blocker
finding) is never held: its wake is headed `finished: needs you: <what>` (or
`finished: blocked`) and skips the eight-second sibling batching, for
delegated and message-only helpers alike; the no-progress watchdog alerts a
message-only helper's lead too. Message subscriptions are durable rows beside
the delivery records (`.deliveries/subscriptions/`), removed when the message
settles and read back at restore. The supervisor saves `latestTurnAt` to the
agent record immediately on `.turnStarted`. At restore, a locally managed
helper linked to a lead by delegation or a saved message subscription gets one
recorded `.turnCompleted(interrupted)` if its saved start is newer than its
last terminal event or it has no terminal event. Its lead gets the usual
**SRC-01** delivery headed `finished: stopped: Array restarted while this
helper was working…`. The persisted terminal event prevents a repeat on later
relaunches. Settled turns keep their outcomes. The interruption is silent for
Mac sounds and phone alerts (H-06). A failed record write is logged, and a
turn without a saved start produces no restart delivery.

In the passing runs, `--helper-completion-check` (R3-2) found both start
stamps on disk before relaunch and saw one delivery each for a delegated and
a messaged helper, with zero on a second relaunch. `--agent-presence-check`
recorded one write at turn start and zero across 500 streaming deltas. At
restore it marked unfinished Claude and Codex children interrupted and
preserved finished outcomes.

A pending batch for a deleted lead, or one Array can no longer push into, is
dropped instead of re-arming the flush timer every 0.1 s. Each lead's journal is
read once per launch (staged and held rows), where delivered rows older than
seven days are pruned; archiving an agent prunes delivered rows naming it as
lead or helper. `operation.get` on a queued message gives a push lead the same
pointer-only answer as any other lookup. The steer handoff gives user steers
priority only for steers it would actually take, so an uncertain one no longer
spins the take-and-return loop. Witnesses: `--helper-completion-check` (R3
cases, including one driven by the production flush timer on a frozen clock)
and `--helper-wake-setting-check` (queued-message lookup).

Usage pauses (usage-resume, 2026-11-18). A helper turn that ends on its CLI's
usage stop is not a failure: the supervisor records a per-agent usage pause
(`AgentSupervisor.openUsagePause`, the agent's own account and the stated
reset) before the transient retry, failure signal, helper result or queue see
the turn, and delivers it as an interrupted turn carrying the CLI's line. Its
lead receives ONE delivery headed `finished: paused for Claude usage; Array
resumes it at 10:20 PM` (or `…resumes it when usage frees up` with no stated
reset, or `…when someone resumes it` with Resume automatically off), never
`failed`; the spawn-result file carries the same words. Array then resumes the
SAME session on the SAME harness with one continuation turn — at the reset, at a
later success on the same account, at a reading under 99%, or when fallback
selects an account with room — a lead's helper like any other agent, leads
first, then oldest stop, one agent per `usageResumeStagger` (5 s) with no cap,
never a fresh session or another CLI. A resume refused for now (the agent or its
checkout is busy) stays automatic and is tried again 30 s later; an agent with
no existing session, or a shared agent, waits for a person. The resume leaves
the lead a progress NOTE (`resumed after the Claude usage reset, on the same
session`), which never starts a lead turn. Witnesses:
`--agent-usage-resume-check`, `--usage-resume-herd-check`.

The notice names the account that reached its limit. If the Settings pick
changed, the lead also hears which login is now selected for the CLI and
whether its helper is resuming there on the same session. Otherwise the lead
hears whether another account has room. With automatic fallback enabled, a
usage stop on the current pick or a delegation that finds the pick exhausted
uses the same account switch as Settings, and so does the resume timer while
agents are paused on a spent pick, including when another account later reads
as having room or reaches its reset. Array selects the verified signed-in
login with the most headroom and posts one workspace notice (MAC-16). Running
turns finish on their original login. The new pick's own usage controls resume.
A newer quota reading with a reset for the same exhausted window supersedes
that account's older stop deadline. Automatic switching cannot flip between
two spent accounts: an account that stopped, or read used up, with no reset date
is not a fallback target until a fresh reading shows room (or a stated reset
passes), so each stop moves the pick at most once, then the app re-reads on a
10 min probe. An account a person chose while it already read used up is pinned:
fallback leaves it selected, the row keeps the used-up state with Switch, and
one notice (MAC-17) names the account with room; the pin ends when the account
shows room or the person switches. A lead's `retryOf` on a helper with a Claude session continues
that agent. A replacement
marks the old one `supersededBy` and cancels its queue with a note to each sender.
Witnesses include `--delegation-account-check`, `--usage-pause-account-switch-check`,
`--usage-account-fallback-check`, `--usage-switch-when-needed-check` (cases 10, 11) and
`--helper-retry-session-check`.

One rule, every path. `AgentSupervisor.usagePauseDue` is the single answer to
whether a usage-paused agent runs: the account its next turn uses has room and
automatic resume is on. No helper waits for its lead and no `left these helpers
paused` note exists. The resume tick, the lead's "switched … and is resuming it
there" line, message delivery and the rail's Resume all read it. If the pick is
spent, the notice says the helper waits for room on that login. A message (not
a note) waiting in a usage-paused agent's queue is an ask: when the account its
next turn uses has room the message resumes it at once on its own session
(continuation, then the message) and is delivered `queued`, never `held`; the
rail's Resume does the same. Only with no room is a message `held`, and its
`heldReason` names the reset time (`Array resumes it at 1:00 PM, when usage
returns …`), or a usage reading with no stated reset, or a person's Resume
when automatic resume is off. Held agent messages are
never replayed after the agent has been resumed on its session: when a
`retryOf` continuation or a usage resume starts the agent's next turn, every
agent message held in its paused queue rides that turn as ONE note (`Note:
these messages were held while you were paused … Act on each one, in order,
unless this turn's work already covers it or a later one replaces it`), and
each sender's outbox entry settles with the reason `Delivered as a note with
the retry that resumed it` (or `…with its usage resume turn`). Typed input,
steers, helper notes and helper results stay queued as before. Before this,
two messages held at 11:07 each ran as a turn of their own after a retry had
finished the brief. Witness: `--usage-hold-truth-check` (case 4).

The sidebar reads the same rule through `AgentSupervisor.stampSidebarUsage`.
An agent that automatically resumes remains working. A hold that requires
a manual resume keeps the completed turn's clock. Usage details
and account actions stay with the agent's transcript, hover details and
queue rail. Resume in the queue rail calls `resumeQueueByPerson`: a
usage-paused agent with room resumes on its session (continuation with any
held messages as a note), even with automatic resume off. Witnesses:
`--usage-hold-truth-check` (including a Resume press on a mounted tile),
`--sidebar-dogfood-check` and `--sidebar-truthful-rows-check`.

Progress text and output emitted after a result was delivered (the +16 s case,
or a report filed after the turn) become durable queue NOTES (`helperNote`), one
per helper, lead and kind, replaced while they wait. A note never starts a turn:
it joins the lead's running turn at a tool boundary, or rides along with the next
helper delivery, and is gone once used; a helper's own result supersedes its
progress note. Every helper item (results and notes) is staged as a helper item
at the TAIL of the lead's queue, in completion order; user steers, follow-ups and
compactions are always queued ahead of helper items. When the lead goes idle the
drain takes every pending helper item into ONE attributed batch prompt and one
turn. Each merged queue entry keeps its own durable custody and settles with the
turn that carried it; only the first is echoed. Quiet outcomes: a held turn and a
note send nothing on their own; nothing here alerts the user. No new alert
sender, recipient, sound or tap action. Witnesses: `--helper-completion-check`
(scripted Claude-shaped runner: P1, P3, P4, P5, P6, P7 cases),
`--helper-wake-setting-check` (P2 one channel: no switch, no `wait_agents` on the
production Claude/Codex MCP config, no body before delivery, collect control),
`scripts/check-helper-delivery-pi.mjs` and `check-pi-helper-waits.mjs` (Pi
registers no `wait_agents`), `scripts/check-interruptible-helper-waits.py` (push
lists and serves none; collect keeps the interruptible wait) and CoreChecks
`--workspace-mcp-check` / `--role-registry-check`.

For **SRC-01**, a transient helper provider failure reserved for a host
retry is withheld from terminal delivery. **SRC-02** retains existing runtime-error
handling; there is no new direct alert sender. Success, exhausted retries,
a work failure or an explicit Stop reaches the existing delivery path. The
provider-retry supervisor witness observes exactly one final terminal event,
including quiet intermediate failures; this is offline source-delivery coverage,
not a claim of real Mac/phone presentation. Existing activity, snapshot,
recipient, suppression and tap policies continue to govern those surfaces.

Sources: `ManagedAgentActivityBridge.swift` in Core/AgentProviders;
`recordManagedActivity`, `scheduleCompanionSyncPublish`, `agentActivity` in
App/ContinuumApp.swift; Sync/DesktopCompanionSyncService.swift;
RelayNIO/RelayServer.swift.

SRC/PUB rows describe the installed legacy activity stream unless a source
variant is stated. HOST/OWN below are the independent source-only task producer
and handover; after OWN-01, legacy activity is inventory rather than a second
hosted notification source.

## Hosted alert classifier: exhaustive ordered branches

### Explicit task state (implemented in source; not deployed)

Source schema 4 accepts authenticated desktop `kind=task.batch.v1` with a
persisted publisherID, monotonic revision and full bounded task snapshot. Each
task carries version 1, taskID, rootRunID, membershipComplete and members
(agentID, runID, parentRunID, state, optional requestID). `task.state.v1` remains
the pure classifier's input; standalone network publication is rejected.
The source Mac supervisor supplies explicit accepted-turn/delegation/queue
provenance independently of tile ingestion. Rollout: production Fly runs this
relay policy since v16 (31 October 2026, schema 4) and the batch-cost change
below since v18 (schema 5). The installed Mac publishes `task.batch.v1`, as
seen in production logs that day. No production consolidation claim follows from these
source changes. OWN/HOST paths describe the handover and producers.

| ID | Trigger / policy | Outcome / recipient / tap |
| --- | --- | --- |
| T-01 | Malformed/unsupported task, duplicate runs, missing root/parent, cyclic/disconnected ancestry, attention missing bounded request identity | Reject projection; no surface request |
| T-04 | Valid member needs approval/input, including while membership incomplete | One selected blocker alert to active registered phone, linked to that member's agent; approval prioritized then stable run order; identity includes task/run/request |
| T-02 | No attention; incomplete membership (including a Managed lead's task whose ask is open, HOST-08), unknown state (including a live native Claude schedule), or cancelled child without evidence of successful objective | Quiet, nonterminal projection; never infer completion |
| T-03 | No attention/unknown membership; any running or queued run, including grandchildren | Quiet; child success and parent success while descendants run cannot produce completion or end Live Activity |
| T-07 | All runs settled; root cancelled/interrupted | No completion alert; cancellation semantics on other surfaces |
| T-05 | All runs settled, root not cancelled, at least one failed run | One root failure alert; no standalone child failure while root runs |
| T-06 | Complete membership and every participating run succeeded | One root completion alert |

T-04/T-05/T-06 share existing active-recipient filtering, persistent leased claims,
Apple failure handling and deep links. Terminal collapse is per task rather than
instance; terminal identity is stable across snapshot reorder/replay and distinct
for a new task using the same agents. Existing DEL/SUR delivery paths still apply;
Task mode suppresses push-to-start and publishes one workspace aggregate to existing update tokens/widgets; simultaneous attention fanout remains outstanding.
Cost and logging of a task batch. A `task.batch.v1` publication carries every
task the Mac still knows (336 in production on 31 October 2026). The relay
re-decides only a task whose decision identity differs from the one it last
recorded for that owner (`notification_ownership.task_keys`, relay schema 5).
An unchanged task costs no query, no outbox work and no log line. A task whose
alert the outbox refused for capacity stays undecided, so the next batch queues
it. Delivery drains the outbox once per batch and logs one
`relay.notification.batch` line: the event, the task count and the count per
T-path. Per-alert outcomes (queued, superseded, acceptedByApple,
deduplicated...) remain in the outbox and delivery traces. What changed:
T-02/T-03/T-07 no longer log a per-task `suppressed` trace on every batch, and
a republished terminal no longer logs a per-task `deduplicated` trace. The
republish still sends nothing. Before this, every batch re-decided, re-queried,
drained and logged every task: 5,318 SQL statements and 401 log lines per
event at 400 tasks, which stalled the production relay's health endpoint for up
to ~45 s. Witnesses (RelayIntegrationChecks, reported by the matrix and
`scripts/check-relay-linux.sh`): `task batch load` asserts that per-event
statements and log lines are the same at 40 and 400 known tasks (30 and 0), and
that a completion alerts once; `task batch capacity` asserts that a
capacity-refused completion is queued by the next batch. The HTTP task policy
check reads T-paths from the batch line. Each was RED under its mutation.

The alert outbox below now applies in source; no settle window has been added. Host lifecycle and ownership have offline checks; physical phone receipt/display and exact-task navigation remain unverified. Matrix evidence is recorded in the slice handoff.

Evaluate top to bottom against the selected object. Conditions overlap; order
is part of the current behavior. Names are sanitized; payloads omit transcript,
source summary, paths and tools. Current alert destination is every active
`.apns` registration row for the desktop instance, not a task-selected phone.

| ID | Condition, after earlier rows failed | Category / visible result | Interruption / collapse | Current tap |
| --- | --- | --- | --- | --- |
| H-01 | status=needsAttention AND approvalRequestId present | N1: Approval requested | Time-sensitive, no collapse | Payload agent deep link; Approve/Deny actions registered |
| H-02 | status=needsAttention | N2: Agent waiting for input | Time-sensitive, no collapse | Agent deep link; Open action |
| H-03 | Settled status AND terminalOutcome=failed OR runtimeError | N4: Agent failed | Active; instance-wide terminal collapse | Agent deep link |
| H-04 | Settled status AND terminalOutcome=succeeded OR status=done, excluding H-06 | N3: Agent finished | Active; same instance-wide terminal collapse | Agent deep link |
| H-05 | Working/configuring/stale even with an older terminal outcome, or idle without outcome | No alert payload | No alert request; other surface variants can still update | None |
| H-06 | Settled status AND terminalOutcome=cancelled/interrupted | No alert; cancelled Live Activity cannot claim completion | Non-alert surfaces can update/end with idle phase | None |
| H-07 | Selected activity has invalid agent UUID | Reject projection | No surface request | None |
| H-08 | Selected activity has non-string/unknown status or malformed/unknown terminal outcome | Reject projection | No surface request | None |

Validation H-07/H-08 runs first; attention H-01/H-02 then wins; non-settled
H-05 precedes terminal handling; cancellation H-06 precedes failure/completion.
Each decision uses RelayNotificationPath and emitted alerts carry notificationPath.
Current defects still present: attention wins over failure; one child completing can
alert while parent or siblings work; snapshots still select only one agent. Preferences,
task ancestry, prior state and foreground agent visibility are not consulted.
APNs collapse is not a completion barrier or durable application dedupe.
Durable dedupe now comes from notification_claims, not the collapse header.

Source: RelayCore/RelayAPNSService.swift, `project`, `findActivity`, `makeRequest`.

## Authoritative host and exclusive ownership (source only)

```mermaid
flowchart TD
    U[Accepted user turn] --> L[Persisted Mac task/run ledger]
    C[Explicit delegation or observed provider child] --> L
    Q[Queue admission before await / durable item ID] --> L
    P[Validated runner generation + provider turn] --> L
    L --> B[Bounded coalesced + periodic task batch]
    B --> V[Relay validates publisher / revision / entire graph]
    V --> O[Atomically persist owner + cancel legacy backlog]
    O --> T[T01..T07 task policy]
    O --> X[Legacy activity stays inventory only]
    T --> R[Original recipient cohort + durable alert outbox]
    T --> A[One aggregate: widget / existing Live Activity update]
    A --> N[No task-mode push-to-start]
```

| ID | Trigger | Policy → recipient/surface → outcome |
| --- | --- | --- |
| HOST-01 | Accepted ordinary user send, including headless agent | Persist new task/root run before starting runner; later sends do not inherit lifetime agent ancestry; stream content is never serialized |
| HOST-02 | Explicit agent delegation/new child, or provider-observed child | Bind actual parent run; provider source replay reuses original child membership, including after parent starts a new task |
| HOST-03 | Accepted queue/steer/queued compaction/readiness hold, including busy agent messages | Commit admission barrier and reserved run before storage await; durable item UUID follows normal drain, forced send and consumed steer; accepted queued work prevents completion; busy API messages commit a durable caller/key/item outbox before acknowledgement, activate result subscriptions only at actual turn start, restore queued work paused, and report storage failure without admission; helper waits query only their caller’s pending-input reason and return within the polling interval on held/unconfirmed steer (`user_steer`) or queued message (`inbox`), without consuming either or emitting a notification; waits have a 60-second cap, deadline-bounded HTTP polls and return cached helper states immediately on pending input |
| HOST-04 | Matching provider lifecycle/request, cancellation/queue clear | Current runner generation plus provider turn fence; cancelled queue stays cancelled; cancelling a durable agent message records its terminal result before removing the item; consumed steer settles with parent; child result settles its own run only; MCP `notifications/cancelled` cancels only its matching in-flight call and returns partial helper status, without stopping helpers or emitting a notification. `agent.stop` on a held helper (usage pause, a sibling writing its checkout, a paused queue) first blocks new turns on its queue, then withdraws every message a lead, peer or person queued for it through that same cancellation (each agent sender's result reads `Withdrawn by array_stop_agent before its turn started`), ends a usage pause without its continuation turn, and lifts its block only after the removals reach the store, so a drain already in flight cannot start a withdrawn message. Results from the helper's own sub-helpers stay queued and are still delivered (`stillQueued`); the queue is never left paused for them. Witness: `--held-helper-truth-check` |
| HOST-05 | Restart, restored backup, imported legacy queue, missing result, invalid request identity, unknown background work (including acknowledged native Claude schedules) or unrouted provider descendants | Persist/retain unknown or incomplete membership; no guessed success. Restored queues hydrate without a tile. A newer relay revision fences an older local backup. Buffered provider events withhold membership until their announcement supplies a valid parent route; invalid announcements keep it incomplete |
| HOST-06 | Task metadata changes; continuous activity; paired service running | App uses bounded 0.5s coalescing, service serializes/join-repeats latest task publication before inventory, periodic 10s task refresh; missing canvas/inventory cannot block task metadata |
| HOST-07 | Relay lacks advertised task.batch.v1 capability | Keep legacy inventory/publication; do not activate task ownership. Owner mismatch, ledger failure or wire capacity failure withholds task publication with redacted diagnostics; inventory remains useful |
| HOST-08 | A Managed lead's turn starts a task, or joins one, while it answers an ask (`.plans/119` S6) | The task is published with `membershipComplete: false` while any ask it served is open, so the relay holds it at T-02 (quiet) however its runs settle. When every such ask has closed as done, not met or ended and none of its jobs is still working or needs Dylan (the strip's test), the hold lifts and the relay decides once: T-06 one completion, or T-05 one failure. An ask collects the task of every lead turn about it: Dylan's message, a correction, a chip answer, a merged ask, and a turn that a helper's result, an alert or a wakeup starts while the ask is open. It releases one of them and no other; the rest stay held (quiet), so it says "finished" once however many turns it took, across relaunches too. The newest task speaks, before that one that no other open ask also waits on. A Done ask speaks through a task with no failed run when it has one, so a failed helper whose retry worked sends "finished", not "failed"; it says "failed" only when every task the phone can hear holds a failure (a retry inside the same lead turn, with no later turn). A task whose run was stopped or cut off can say nothing, so another of the ask's tasks speaks; if every one was cut off, the ask stays quiet. A message queued or sent into a running turn joins that turn's task, and one message can open two asks: such asks share that task and so one alert, sent when both have closed, unless one of them also has a later task of its own. A merged ask brings its tasks and its question along. A lead turn that fails, whatever started it, is released at once as T-05 when the asks it serves have no job still going and no message or helper result waits for the lead; the ask stays open, and only Done is announced after that, from a later task. A failure while a helper still works, or while the lead has more to read, stays quiet: the next turn goes on with the ask. A helper's old report does not finish its job when work sent after it failed or was cut off, so the ask stays open and quiet. A lead that closes an ask while a helper runs or has a question for Dylan sends no early "finished": the hold lifts when the last such job settles, re-checked on each helper or lead state change, with or without a tile. That covers a helper started in an earlier turn, whose run is in another task. The ledger records which lead such a task waits for, so a relaunch re-checks it once, after restore has settled every helper (and once a helper's saved queue is read), and opens no other lead's asks. This re-check only releases: later work on the closed ask never holds the task again, so "finished" is published once. A helper the quit cut off is no longer working, so it does not keep the hold; a task its own run is in stays T-02. A dropped ask, and a lead task about no open ask, stay held: quiet. A merged ask follows the one it joined. T-04 blockers still alert while held. Plain agents and helpers' own tasks are unchanged. The hold is persisted in the ledger, so a relaunch keeps it. `--lead-ask-phone-check` drives the real send, delegation, report and the rule's close, a close while a helper's question is open, a close while an earlier turn's helper runs, three relaunches, a corrected ask, a chip-answered ask, an ask with two merged messages, a split message, a lead turn that fails before and after delegating, a failed helper whose retry works, work finished after a quit, a lead turn on a failed helper's result that fails too, and a follow-up that fails or is cut off after its report, and reads the published snapshot; the relay's mapping of that snapshot is `RelayTaskPolicyChecks`. Not built: the phone alert names the task, not the ask; an ask's question (`needsYou`) does not reach the phone |
| OWN-01 | Valid full task batch commits | First batch establishes publisher and quiet baseline atomically with event/outbox supersession. Baseline decision IDs stay quiet across interim unknown/recovery. Later task decisions fix currently active recipient cohort; replay cannot enroll a newly paired phone |
| OWN-02 | Legacy sync.message after task owner exists | Inventory persists/fanout continues; no legacy alert, widget or Live Activity sends; pending pre-handover legacy alerts close in the ownership transaction |
| OWN-03 | Older batch revision or delayed delivery wake | Event may commit as inventory history; no owner rollback, old alert enqueue or stale aggregate wake. Already submitted Apple requests cannot be recalled |
| OWN-04 | Same publisher/revision with different canonical task graph | 409 notificationRevisionConflict; event/sequence/ownership/outbox roll back together. Canonical member/task order alone does not conflict |
| OWN-05 | Different publisher attempts to claim an owned instance | 409 notificationOwnerMismatch; no takeover or reset. Restoring/replacing publisher identity needs a future explicit recovery workflow |
| OWN-06 | Invalid batch/graph/version/bounds or standalone task.state.v1 publish | Reject entire publication; no partial task ownership or notification. Companion credentials cannot read owner/publish state |
| OWN-07 | Task delivery/sign/storage preparation or ownership lookup failure | Static redacted failure diagnostic; unavailable ownership evidence suppresses legacy fallback on every hosted surface. Committed alert intents retain outbox recovery semantics; best-effort widget/Live Activity update is not retried |

Task snapshots always carry live work: a task with a run running, queued or
waiting on a person (needsInput/needsApproval, including an `agent.notify` wait
that outlived its turn), or an admission in flight. Every other task (unknown,
incomplete or settled) rides only for 24 hours after it or any of its runs last
changed (`CompanionTaskLedger.quietTaskWindow`). Settled tasks are also capped
at the newest 128. A task that leaves the batch stays in the local ledger, and
any change brings it back with a fresh decision.

What leaving affects, checked against the paths:
- T-02 and T-07 decisions are quiet, so an unknown or cancelled task leaving
  sends and cancels nothing.
- The relay closes pending outbox rows whose task left the batch (OWN-01
  supersession). The window is 24 h against the 1 h alert lifetime (OUT-01),
  so no pending alert can be cut short.
- T-04 attention never ages out, because a waiting run is live.
- The task-mode workspace aggregate (widget / Live Activity update) is computed
  over the batch. Once old unknown tasks leave, it reads `done` or `working`
  instead of `stale`.
- An old task that changes again, for example an unknown run later reported
  failed, re-enters as new relay work and can alert (T-05/T-06). That is
  correct: the change is real.
- Before this, every restart's in-flight turns became unknown tasks that rode
  every batch for ever: 290 of 349 in production on 31 October 2026, heading
  for the 512-task cap where publication is withheld (HOST-07).

Witness: ContinuumRevivedRelayChecks `task batch retention`. Over 5 simulated
days, with 120 restart-orphaned tasks a day, the batch stays at 120 or fewer.
Through the relay's own store, a new completion queues one alert, a task
waiting on a person stays, and a changed old task rejoins. It was RED with the
window removed (day 5 exceeds the wire cap). Local provenance/tombstones are
retained; snapshot history is not local ledger garbage collection. Wire limits: 512 tasks, 4,096 members total,
1,000 members per task. Exhausting those bounds with unsettled work throws and
withholds publication; it never truncates unknown/live membership into a false
completion. Local ledger and compact relay ownership/tombstone growth still need
a retention policy. Local ledger uses AtomicWriter + three backups; unreadable
state does not mint a fresh publisher. Unknown imported queue provenance and
late/promoted steer receipts, indeterminate compaction and crash-window admission/dequeue ambiguity stay conservative and may withhold a
completion indefinitely. Queue-store persistence failures also cannot prove
successful work. This slice adds no automatic recovery inference.

Attention targets the actual member's agent with existing N1/N2 actions.
Task alerts in source now carry exact agent/task/run/instance destinations (IOS-03); deployed v15 retains agent-only links. Physical phone navigation,
chat, foreground-view suppression, category budgets/preferences and recovery after
a failed/cancelled child remain future slices. The agent `array_notify` tool is
NOTIFY-01…07 below.
No settle-window timer has been added. Hosted task mode is one source across
alert/widget/Live Activity pushes; Mac-local awareness and phone-local surface
projection retain their separately mapped behavior.

## All declared phone categories

| ID | Code | Declared meaning | Current hosted automatic trigger | Other sender |
| --- | --- | --- | --- | --- |
| CAT-01 | N1 | Approval requested | H-01 | Diagnostic fixtures |
| CAT-02 | N2 | Waiting for input | H-02 | Diagnostic fixtures |
| CAT-03 | N3 | Finished | H-04 | Diagnostic fixtures |
| CAT-04 | N4 | Failed | H-03 | Diagnostic fixtures |
| CAT-05 | N5 | Still-working digest | None implemented | Diagnostic fixtures only |
| CAT-06 | N6 | Desktop connection changed | None implemented | Diagnostic fixtures only |
| CAT-07 | N7 | Device/security changed | None implemented | Diagnostic fixtures only |
| CAT-08 | N8 | Session reaped/revived | None implemented | Diagnostic fixtures only |

Core PushCategory declares N1–N5/N7 enabled by default, N6/N8 disabled, N7
non-muteable. Those preferences govern the separate Core sender; they are NOT
enforced by the hosted classifier. A declared category or registered action
does not prove a production trigger. N7 currently does not notify on revocation.

## Other phone surfaces and device lifecycle

| ID | Trigger → route | Result / silence / failure |
| --- | --- | --- |
| SUR-01 | Projectable relay event → `.widget` token | Background APNs, instance widget collapse, no banner; token kind supported but ordinary phone setup does not register a separate widget token |
| SUR-02 | Projectable relay event → `.liveActivity` token | Live Activity update/end; terminal projection ends it; currently based on one agent, so can end while others run |
| SUR-03 | Each projectable relay event → `.liveActivityStart` token | Push-to-start payload; terminal still uses end; same one-agent aggregation weakness. Repeated working snapshots can resend start; no durable per-task start gate. Apple accepted repeated working starts in the v15 recovery sample; resulting phone activities were not observed |
| SUR-04 | iOS projected rows → SystemSurfaceCoordinator.publish | Writes app-group widget cache, reloads timeline, sets badge to attentionCount, updates/starts/ends local Live Activity |
| SUR-05 | Local Live Activity counts become zero | End existing activity; no independent alert |
| SUR-06 | Phone unpairs/clears | Best-effort unregister all token kinds; clears widget, badge and local Live Activity; no security push generated |
| REG-01 | Paired phone enables permission, or already authorized | registerForRemoteNotifications → token callback → save token → hosted registration |
| REG-02 | Permission denied / not now / token registration fails | No successful registration through that attempt; diagnostics only |
| REG-03 | Token rotates / pairing reconfigured / activity tokens appear | Upsert registration by device+kind; activity-start observation requires supported iOS |
| REG-04 | Unregister request fails while unpairing | Local credentials/tokens still clear; server registration may remain |
| REG-05 | Desktop/admin revokes device credential or whole instance | Push lookup requires a live instance and active companion credential for the device; all four surfaces are excluded, including after restart. Cached socket command authority is a separate remaining gap |

Sources: iOS SystemSurfaceCoordinator.swift; RelayCore/RelayStore.swift;
iOS PushNotificationAppDelegate in ContinuumApp.swift; SystemSurfaces models.

## Delivery and presentation outcomes

The source outbox below is implemented but **not deployed**. Production v15
retains the earlier best-effort alert delivery until a separately authorized
rollout. Non-alert widget/Live Activity surfaces still use best-effort delivery
in the new source too.

| ID | Condition | Current outcome |
| --- | --- | --- |
| DEL-01 | APNs inputs missing at relay startup | No pushDelivery service/worker; sync operates and eligible alert intents remain bounded in SQLite until configuration is restored or they expire; capacity rejection stays explicit |
| DEL-02 | Configuration/key setup throws | Startup/configuration error path; not notification delivery |
| DEL-03 | Projection absent, no registrations, inappropriate kind payload, empty token | No request for that path/registration |
| DEL-04 | APNs request succeeds | Alert acceptance tombstone and removal of queued body commit together; acceptedByApple trace is distinct from phone display |
| DEL-05 | APNs HTTP 410 | Alert: terminate intent and invalidate only the token generation used by that attempt, preserving a token registered meanwhile. Non-alert surfaces retain legacy registration invalidation. tokenInvalidated trace |
| DEL-06 | Other APNs HTTP status, transport/sign/storage failure | Provider outcome trace plus OUT lifecycle below: alert transient failures retry; permanent responses close. Non-alert surfaces remain best effort. Worker preparation/storage exceptions log OUT-12 without error values |
| DEL-07 | Relay exits after committed publication, before detached delivery | Event and eligible alert intents already committed atomically; worker recovers without a new publication. Before-commit failure rolls back event/sequence/intents together |
| DEL-08 | Same accepted source event is republished with a new relay sequence, or arrives concurrently | Per-registration transactional claim suppresses a repeated alert; deduplicated trace. Digest uses agent/request/run and decision path plus source timestamp; falls back to source sequence/replica when timestamp is absent. Inventory positional renumbering does not create a new event. Summary/name/transcript are excluded |
| DEL-09 | Attempt abandoned before completion | Worker reclaims its 120 s lease without republish; stale lease owners cannot finalize replacement work or revoke a fresh token |
| DEL-10 | Provider rejection or transport exception | Alerts use bounded automatic retry below. Source replay cannot reset due time, expiry or total attempt budget |
| IOS-01 | Notification arrives while app foreground | Delegate requests banner/list/sound/badge, including when viewing that agent |
| IOS-02 | Notification arrives background/terminated | OS presentation subject to device authorization/settings; physical acceptance not yet witnessed by this audit |
| IOS-03 | User taps notification or Open | Source: validated array/continuum agent UUID link → paired-instance fence → Agents NavigationStack exact agent. Cold launch buffers the URL until model/pairing loads. Task alerts carry task/run/instance IDs and show that exact task, never the latest task on a reused agent. Legacy links open the agent with an explicit missing-task message. Invalid/foreign links show unavailable; missing/deleted agents remain unavailable rather than opening another agent. No command authority from a URL. Production v15/installed phone still select only a tab. |
| IOS-04 | User chooses Approve/Deny | handlePushAction checks scope/IDs → respondToApproval; errors logged. **Production (installed phone, v15 relay): broken before the Mac.** The phone publishes `sync.message` to `/v2/events`; the hosted relay requires `publishState`, which a phone never has, so it answers 403 and nothing reaches the Mac (the Mac's seam was also always unknownRequest). **Source (not deployed):** on a hosted (https) relay the phone sends `approval.respond` to the relay command queue (CMD-01…07); the Mac answers through `AgentSupervisor.respondToRequest`, which only reaches a request the agent has open, and reports `sent` (handed to the CLI; the request leaving the activity is the CLI's answer), `unknownRequest`, or `unauthorized`. Gap: unreachable by design for now. The Mac does put the request id on needsAttention events (`ManagedAgentActivityBridge`), but managed agents never open approval requests (Claude runs with `bypassPermissions`, Codex with `approval_policy=never`, and no production runner implements `AgentRequestResponding`), so no approval row exists for real agents until permission prompts are turned on |
| IOS-05 | Remote background callback | refreshNow + non-navigating deep-link handling; callback reports newData, but relay refresh does not await an actual new fetch |
| IOS-06 | Missing model, invalid action/IDs or insufficient scope | No valid approval intent; may fall back to opening deep link; no implicit authority |

### Phone commands through the relay queue (source only; not deployed)

Phone Stop and Approve on a hosted relay. Owners: `RelayStore` command
functions, `RelayServer` `/v2/commands*`, `RelayCommandChannel` and
`CompanionCommandReceiver` (`ContinuumRevivedSync/CompanionCommands.swift`),
`DesktopCompanionSyncService.perform`, `CompanionCommandActions`. Witnesses:
`ContinuumRevivedRelayCoreChecks` (`runRelayCommandChecks`),
`ContinuumRevivedRelayChecks` (`runCompanionCommandDeliveryChecks`, over HTTP
against the real relay server and the Mac's sync service), app
`--companion-command-check`. Needs the schema-6 relay and a new phone build;
the deployed v15 relay has none of it.

| ID | Condition | Outcome |
| --- | --- | --- |
| CMD-01 | Phone sends Stop or Approve | `POST /v2/commands`; relay checks the phone's capability for the kind (`stopAgents` / `respondToApprovals`), stamps the authenticated device, stores the payload (≤16 KiB). Unknown kind 400, Mac or missing capability 403 |
| CMD-02 | Same idempotency key again | Same receipt, one command. Same key carrying a different command: 409 `commandConflict` |
| CMD-03 | Mac offline when sent | Command waits. The Mac collects everything unanswered (`GET /v2/commands/pending`), not from the event head, so it runs when the Mac returns |
| CMD-04 | Not collected within 10 minutes | Never collected or run; a late result is not stored; the phone reads `expired` and says nothing happened. Every row, answered or not, is deleted a day after it was sent, on the next command from that Mac's phones |
| CMD-05 | Sending phone revoked before collection | Its queued commands are not collected |
| CMD-06 | Mac runs it | Stop: `accept(.stop)` (the composer's interrupt-first Stop) → `stopped`, `notRunning`, `notFound`, `unsupported`; Approve: `respondToRequest` → `sent` or `unknownRequest`. Result posted once; first result wins; a result whose post failed is re-posted without re-running |
| CMD-07 | Phone waits 5 s for the result | `completed` shows the Mac's outcome in plain words; still `pending` says the Mac has not picked it up yet and will within 10 minutes if it comes online; another phone of the same Mac cannot read it (404) |
| CMD-08 | Phone shows an agent's detail (transcript request) | Every 5 s while open, `transcript.request` (capability `readTranscripts`) carrying the key id and the version shown, never content. The Mac publishes the transcript as an encrypted `transcriptEnvelope` event → `published`; same version → `unchanged`; no transcript → `unavailable`; a key the Mac does not hold → `unknownKey` (a phone paired before the pairing secret; its card asks for a re-pair). The key comes from the secret in the pairing link's fragment, which the relay never receives. Witness: `runCompanionTranscriptDeliveryChecks` (also asserts the relay's files hold neither the transcript text nor the secret). Not a notification: no banner, sound or badge |
| CMD-09 | Phone sends an agent a message | `agent.message`, needs `sendMessages`, which the relay grants only to a phone that asked at pairing (`wantsMessages`, sent only with a pairing secret); older phone builds keep the exact set they accept, others get 403. The text is sealed on the phone (key from the pairing secret; the command's key and agent bound in) and opened on the Mac, which runs it as typed text through `AgentSupervisor.accept(.send)` → `accepted`; a running turn → `busy` (no queue or steer from the phone yet); `notReady`, `notFound`, `empty`, `refused`; won't open → `invalid`; unknown key → `unknownKey`; a Mac without the handler → `unsupported`. The phone keeps the draft until `accepted`, and a retry resends the same sealed bytes, so one prompt. Across a Mac crash too: the Mac journals each message on disk (`CompanionCommandJournal`, `companion-command-journal.json` in its own app-support dir, entries dropped after the relay's 1-day retention), marked started before the hand-off and its result after. On restart a journaled result is re-posted without running, and a message started with no result is not run again and answers `interrupted`; the phone says "Your Mac restarted while sending this. Check the agent before sending it again." and keeps the draft (a retry is a new seal). Witnesses: `runCompanionReplyDeliveryChecks`, `runCompanionMessageJournalChecks`, app `--companion-command-check`. Not a notification |

Sync-message Stop/Approve (`agentStopRequest`, `approvalResponse`) remain for
the local relay and CloudKit paths, now through the same Mac actions.

### Durable hosted alert outbox (source only)

Only `.apns` alert intents enter this queue; policy-suppressed/unprojectable
events never enqueue banners. The installed Mac's legacy classifier and the
opt-in task classifier both enter the same outbox after policy. Queue bodies are
AES-GCM sealed redacted alert envelopes bound to instance/recipient/decision,
with no original summary/transcript,
registration token or authorization header. Tokens and authority are read fresh
before each attempt; JWTs are generated by the sender. Existing relay event
payloads retain their existing storage behavior; outbox encryption is not a
claim that every relay table is encrypted.

| ID | Trigger | Outcome / maintained bound |
| --- | --- | --- |
| OUT-01 | New eligible alert identity and active recipient at publication | Intent commits with event, up to 256 pending per instance; expiry fixed at first enqueue +1 hour. Detached publication wake cannot expand original recipients |
| OUT-02 | Due intent, live authority, shared claim available | Transactional lease; attempts increment once; fresh token rechecked immediately before submission; at most 32 claims per drain and 1 s worker poll |
| OUT-03 | Transport error/status 0, HTTP 429 or 5xx | Retry schedule and per-registration cooldown persisted; fresh identities cannot bypass the cooldown. Transport delays 5/20/80/320 s; 429 starts at 60 s with bounded exponential backoff; 5xx waits at least 900 s. Valid Retry-After never shortened; delay beyond lifetime expires instead. A lease taken before another attempt learns cooldown is returned before submission |
| OUT-04 | Apple HTTP 200 | Acceptance tombstone and queued body deletion in one transaction; stable apns-id per recipient/decision and fixed apns-expiration; no phone-display claim |
| OUT-05 | Other response, including permanent 4xx and 410 | Terminal rejection tombstone, no retry; 410 additionally applies DEL-05 token fencing |
| OUT-06 | Lifetime elapsed before attempt or no next retry fits lifetime | Remove body, retain closed identity; no provider request or resurrection from replay |
| OUT-07 | Five attempts used, including abandoned leased attempts | Close exhausted identity; republish cannot reset budget |
| OUT-08 | Recipient credential/token registration/instance revoked before submission | Close pending intent silently; after-lease authority is checked again; no provider submission. Already-in-flight requests cannot be recalled |
| OUT-09 | 256 pending intents already occupy instance | Drop this enqueue with explicit capacityRejected metadata; sync event still commits. Re-publication may enqueue after capacity returns; existing work is not evicted |
| OUT-10 | Pending, accepted or terminal identity seen again | No duplicate intent; no reset of schedule/expiry/attempts. Accepted/terminal identities remain compact tombstones; expiry/exhaustion are not provider acceptance |
| OUT-11 | Old worker completes after lease loss or supersession | Ignore state mutation; cannot finalize replacement lease or revoke newer registration |
| OUT-12 | Alert encoding, encrypted intent/token decoding, signing/preparation/storage failure (SQLite writer contention waits at most 2s) | Invalid sealed intent closes without sending; worker/storage failure preserves durable intent/lease and logs static metadata for recovery, with no SQL/error/payload/header values |
| OUT-13 | New state for same selected agent or explicit task changes decision | Pending prior decision closes as superseded, including quiet/working/cancelled state. Rejected new state also withholds pending alerts when the known envelope still identifies a valid agent/task UUID. Legacy already-closed replay cannot cancel newer pending attention. Task batches first pass the publisher/revision fence, so current authoritative settled state cancels pending attention even when its terminal identity was already accepted; independent task IDs do not cancel each other |

Publication supersession follows received publication order. It does not invent
missing host task revisions or infer identity from unrelated/unknown envelopes;
legacy one-agent selection and source-order ambiguity remain separate gaps.
Direct diagnostic sender calls enqueue explicitly; official HTTP/WebSocket
delivery wakes only the intents fixed by publication. No startup replay of old
event history is performed and a phone paired later is not enrolled retroactively.
Supersession withdraws local pending work; it cannot recall an in-flight request
or an alert Apple already accepted. The expiration header requests the same
deadline from Apple; physical presentation timing has not been verified.

The 5xx minimum follows Apple's
[APNs response guidance](https://developer.apple.com/documentation/usernotifications/handling-notification-responses-from-apns).
Retry-After and age/attempt limits are witnessed with an injected clock; tests do
not wait fifteen minutes or send real phone pushes. Worker starts/stops with the
relay server. Missing APNs configuration leaves it dormant (DEL-01).

OS Focus, notification settings and background scheduling are external delivery
conditions. Keep separate evidence for intent, queued request, Apple acceptance,
phone receipt/presentation and user opening/action. Never report all as sent.
There is an unavoidable uncertain window if Apple accepts and the process exits
before recording acceptance: a later lease recovery may repeat that request.
This implementation does not promise exactly-once phone presentation. Accepted
identity retention and terminal metadata currently grow with alert events;
queued payload retention is bounded separately. Pruning closed identities must
respect the source replay horizon. The additive source outbox migration advances
schema to 3 and preserves v1/v2 authority and accepted identities, without
reconstructing old event history. Deployed v15 remains schema 2. Checks alone do
not deploy it; rollout evidence is recorded below. Source schema 3 rollback to a
binary unaware of that migration has not been exercised; rollout needs a tested
compatible rollback or snapshot restore plan.
Synthetic desktop status rows can restamp source time without a real new turn;
legacy identity remains agent/event based; source task mode uses authoritative task/run IDs. Neither source outbox nor source ownership has been deployed.
Legacy inputs without any timestamp/sequence/run marker are conservatively
deduplicated per agent/request/category; they cannot establish a fresh task.

## Mac local notifications and awareness

These do not pass through Fly or the phone classifier.

Authorization for MAC-01 and MAC-02 is requested on the first banner Array
tries to deliver, never at launch. A denial is quiet: the banner is skipped
with a stderr line, and the Dock badge and in-app awareness (MAC-03..08),
which need no permission, carry on. While banners are denied or not yet
decided, Settings › Notifications & Sounds shows a "Mac alerts" row with a
deep link to System Settings › Notifications › Array (denied) or a button that
asks macOS (not decided). The row re-reads on every app activation and goes
when banners are allowed, with no relaunch; witness `--settings-panel-check`
step 6c. The full permission inventory is in
[macOS permissions](permissions.md).

| ID | Trigger | Policy → surface | Suppression / resolution |
| --- | --- | --- | --- |
| MAC-01 | Human ask count changes during an agent-surface push | The Dock counts one managed lead with an unresolved provider request or current declared ask, regardless of how many helpers in that family ask. Terminal-hosted agents retain the observer's count. If notify=true, app inactive and count 0→positive, a local needs-attention banner carries the count and default sound | Completion, operational failures, watchdog messages, usage holds, and helper declarations are quiet. Ending a turn clears any provider request left open. Active app, notify=false, unchanged-positive/increasing-positive count: no banner. Fixed request ID; OS permission and real bundle required. `--agent-inventory-wiring-check` witnesses the Dock policy through the real host push |
| MAC-02 | Observed installed CLI version differs from persisted prior observation | AgentCLIUpdateCenter → AgentCLIVersionNotice → local banner titled harness/version | First observation records only; same version quiet; Array-performed update records version to avoid duplicate notice; real bundle+permission required |
| MAC-03 | Managed turn completed/failed or runtimeError | AgentSignalReducer → persistent completed/failed awareness; optional configured sound | Runtime identities deduped in memory; cancellation/interruption generate no completion signal |
| MAC-04 | Approval/user-input request opens | Persistent actionRequired awareness + optional configured sound | Resolved request clears action signal; actionRequired outranks success/achievements. Implemented, witnessed by `--agent-awareness-check` and `--completion-awareness-check`: Action required also retires when a turn settles, but only for a request raised during a live turn: turn completion, failure or Stop. A stopped session or an error retires it unconditionally, bound to a turn or not. Only a completed or failed turn leaves its Completed or Failed badge current (before, Action required outranked it and stayed); Stop, a stopped session and an error leave no replacement badge. Quiet case: a request raised with no live turn keeps its badge. Limit: one Action required slot per tile, so a no-turn request can be retired along with an in-turn one. Sound unchanged |
| MAC-05 | Semantic Git push or merge succeeded | Transient awareness (3 s) + optional configured sound | Runtime event identity deduped; lower priority than action/failure/completion |
| MAC-06 | Observed terminal status changes to needsAttention/done | Observed-status signal → same awareness/sound surfaces | Repeated unchanged status ignored; other statuses no signal |
| MAC-07 | Completion arrives while authoritatively actively viewed | Completion-awareness policy can advance read watermark, clear success signal, and acknowledge visually | Failure retains stronger semantics; unknown visibility means away. Does not suppress hosted push |
| MAC-08 | User visits tile; turn starts; request resolves | Clear appropriate live/read attention | Action-required not cleared by ordinary markViewed; new turn clears settled success/failure |
| MAC-09 | User previews sound in Settings | Explicit audio preview | Local only, never phone push. MAC-03…06 and MAC-09…12 audio is quiet in check, probe and QA runs (`AgentSoundPlayer` drops it where playback starts; signals and visuals are unchanged); a normal launch plays. `--silent-check-audio-check` counts attempts |
| MAC-10 | A lead with a tile delegates a helper (`childAgentSpawned`) | Character sound: the shown set's `voices.spawn` clip, else `voices.any`; the ducks and sets without spawn voices are silent | Replayed spawn of the same child ignored; within 1.5 s of the last character sound dropped (one sound per fan-out) |
| MAC-11 | A helper's turn completes; a top-level agent's turn of 30 s or more completes ("over to you") | Character sound: helper → its character's `voices.done.<name>`, else `voices.done`, else `voices.any`, else the set's `sounds.quack`, else bundled Duckherd quack; top-level → `sounds.quack`, else bundled quack | Top-level turn under 30 s, or its start unseen: quiet. Interrupted/cancelled: quiet. Replay ignored. 1.5 s gap applies |
| MAC-12 | A turn fails or a runtime error arrives; an approval or user-input request opens | Character sound: the set's `sounds.honk` / `sounds.chirp`, else bundled honk / chirp | Exempt from the 1.5 s gap. Replay ignored |
| MAC-13 | Every MAC-10…12 event that does not sound | Quiet, recorded with its reason in `AgentCharacterSoundCenter.outcomes` | Toggle off (default) `off`; agent sound master off `masterOff`; characters hidden `charactersHidden`; tile override mutes the matching event `muted`; Array's alert sound played for the same signal `alertPlayed`; gap `tooSoon`; no clip and no bundled file `noSound`. A headless agent (no tile) and a shared agent's guest are never fed. Player failure: logged to stderr, nothing retried; a playing alert of higher priority keeps playing and the character sound is dropped |
| MAC-14 | Workspace API result tile fully outside the canvas | Local canvas edge indicator, silent; click or Return visits via `revealTileForWork`, which focuses the real agent composer while saved history prepares | Visible tiles stay quiet. The indicator follows the replacement view and clears on visibility or visit. Missing/unmounted tile has no indicator. No push, retry, sound or startup presentation. Behavioral leg: `--workspace-api-agent-camera-check` |
| MAC-15 | A sidebar row's semantic status changes during a row push | `AgentInboxView.updateStatusSnapshots` reads the shared sidebar truth and posts `NSAccessibility.announcementRequested` to local assistive technology. The message carries the title and Working, Done or the lead's live human ask. A quota pause with automatic resume retains Working. Respond on a Needs-you incident opens the source of the pending provider request, or its lead for a declared ask | Initial snapshot, elapsed-only changes, repeated status and removed identities are quiet. Usage and watchdog details do not announce. No phone push, local banner, sound or retry is sent by this path. Framework delivery has no acknowledgement. `--sidebar-quiet-inbox-check` drives a routed provider question, Respond and resolution. `--sidebar-dogfood-check` drives quota entry and exit on the mounted sidebar. Actual VoiceOver audio is not witnessed |
| MAC-16 | Automatic usage fallback successfully saves a different Settings account for Claude or Codex | `AgentSupervisor.switchAccountForUsage` → `AppDelegate.setWorkspaceManagementMessage` → workspace success notice and its accessibility announcement. Names the CLI, both accounts and the previous account's reset when reported | One notice per saved automatic switch. It replaces the current workspace notice and can be dismissed or expires after six seconds. Manual switches, finishing turns on the old login, disabled fallback, exhausted alternatives and failed saves are quiet on this path. Local only, with no sound or push. `--delegation-account-check` witnesses the app notice on the mounted workspace. `--usage-account-fallback-check` witnesses one notice per switch and quiet outcomes |
| MAC-17 | Automatic usage fallback meets an account the person chose while it read used up, and another account has room | `AgentSupervisor.switchAccountForUsage` → `onAccountFallbackNotice` → `AppDelegate.setWorkspaceManagementMessage` (same workspace success notice as MAC-16). Names the kept account and the account with room; Settings shows the used-up row with Switch | One notice per pinned account until it has room or the person switches. Nothing is moved, no turn is stranded. A delegation to it is refused naming the account with room. Local only, no sound or push. `--usage-switch-when-needed-check` cases 9 and 10 witness the notice, the kept pick and the refusal |

**MAC-03** also covers the persisted turn result used by the sidebar. Each
synthetic observed-child completion with an error has its own terminal identity. A new
reconciliation can mark the result unread after the previous interruption was
visited. Replaying the same successful Pi completion preserves its read state.
Interruptions remain quiet for Mac sounds and phone alerts. The
`--agent-child-transcript-check` matrix leg verifies the archived interruptions
and the read watermark across restores.

On a finished managed tile, the unread completion appears as a single
Completed badge. After the completion is read, the title bar shows Done.
Ready events from the provider and canvas refreshes keep that completion
display stable while the composer can accept the next prompt.
The pinned title bar shows Done once it covers the Completed badge.
`--agent-tile-chrome-consolidation-check` renders both states, along with
working and failed states, in light and dark appearances. The Codex case in
`--completion-awareness-check` also drives provider completion and Ready
events around a canvas refresh.

Character sounds (MAC-10…13) are Settings › Notifications & Sounds › Sounds from agent icons
(formerly Icon sounds), off by default, under the same master switch and volume, through the same
`AgentSoundPlayer` (AVAudioPlayer, never a subprocess) at priorities below every
alert. They are fed from `recordManagedActivity` beside the alert sounds, for
agents with a tile on this Mac. Precedence: when Array's alert sound for the same
signal plays, the character stays quiet, so one moment never makes two sounds.
Sources: a set's own audio (its `voices`, and its `sounds` replacements), copied
into Array's copy of the set at import within caps (2 MB and 10 s per file, 16 MB
and 64 files per set, must decode as WAV/MP3; each file left out is reported
with its reason), else Duckherd's MIT-licensed quack/honk/chirp bundled in Core's
AgentCharacters resources (credit: Duckherd and Ali Alsalkhadi). The built-in
packs (Street Sigils, Living Chords, ASCII morph, Signal Ghosts) speak from their
own folders in the Mac app, `packs/<id>/` in the character packs bundle, laid out
like an imported set and resolved the same way; each names its own spawn, per-character done and
quack/honk/chirp clips, so none falls back to the ducks' sounds. Witnesses:
`--agent-character-theme-check` (every pack clip resolves and decodes) and
`--character-settings-check` (choosing a pack makes the production speaker use
its folder). Like every Mac
agent sound here, macOS Focus does not gate them: Focus filters notifications,
and these are in-app audio. Witness: `--character-sounds-check` (recording sink,
no real audio), reported by the matrix next to the character legs.

Agent sound master defaults on. Individual events (MAC-03…06) stay opt-in for
an existing install: a key never written reads OFF, so an existing user hears
nothing new. A BRAND-NEW install (first launch, no `registry.json` yet in the
app-support dir; `AgentSoundConfig.seedNewInstall`, called once at launch before
the registry exists, inert in `-check` runs) is seeded with Finished (completed),
Failed and Needs you (actionRequired) ON; Pushed and Merged stay off. A saved
choice, on or off, is never overwritten. In Settings › Notifications & Sounds the
volume, event rows, icon sounds and custom sounds are drawn only while "Play
agent sounds" is on; with it off every event is quiet (master gates
`AgentSoundConfig.resolvedSound`). The iPhone pane shows its push-category
switches only once a phone is paired; hiding a switch changes no stored choice
and no delivery. Settings words: Needs you, Failed, Finished, Merged, Pushed
(tile badges keep Completed / Action required). Witness: `--agent-awareness-check`
(an existing store with no event keys plays nothing; a new store plays finished
and needs-you with a saved Failed-off kept, and all three when unset; explicit
master off is silent) through the production `AgentSignalCenter`. Per-tile overrides and
volume apply. Settings words: Needs you, Failed, Finished, Merged, Pushed (the
tile badge keeps Completed / Action required). The iPhone pane shows its
push-category switches only once a phone is paired; hiding a switch changes no
stored choice and no delivery (a paired phone's categories keep their saved or
default value). Witnesses: `--agent-awareness-check` (a new install plays exactly
finished, failed and needs-you through the production `AgentSignalCenter`; saved
choices override the defaults; an explicit master off is silent). Current audio player stops/replaces
sounds by priority. These controls do not govern APNs sound or MAC-01 default
notification sound. A single runtime event can currently generate independent
Mac awareness, a Mac banner and a phone alert: cross-surface dedupe is absent.

Sources: App/NeedsAttentionNotification.swift; AgentCLIUpdateCenter.swift;
AgentSoundSystem.swift; App/AgentCharacters/AgentCharacterSoundCenter.swift;
Core/Agents/AgentCharacterSounds.swift; Core/AgentAwareness.swift; App/CompletionAwarenessChecks.swift;
ContinuumApp.updateAgentAttentionSurface/recordManagedActivity.

## Diagnostic and alternate paths

| ID | Entry | Actual destination / distinction |
| --- | --- | --- |
| QA-01 | App --push-test | Separate Core APNSPushService sends N1–N8 fixtures using explicitly configured token; can contact real APNs. Never run as a passive check |
| QA-02 | scripts/push-sim-test.sh | Dumps N1–N8 fixtures, invokes simctl push; simulator acceptance does not prove rendered UI |
| QA-03 | RelayCoreChecks injected APNs transport | Captures signed request/payload, no real push; covers registration variants and collapse headers |
| QA-04 | CoreChecks/APNSPushServiceTests | Separate Core classifier/preferences/in-memory-dedupe/error handling, not hosted policy coverage |
| QA-05 | --attention-notification-check / awareness checks | Injected sink/player, not real system delivery |
| QA-06 | --push-payload-dump / --push-payload-dump-check | Fixture file/encoding path, not a notification sender |
| QA-07 | RelayIntegrationChecks | Real loopback HTTP server → publish/persist → hosted sender with fake APNs transport; verifies repeated publish and HTTP revoke outcomes without touching Fly |
| QA-08 | run-matrix.sh --notifications-linux → check-relay-linux.sh → Dockerfile checks target / RelayPackage checks products | Same relay-core and HTTP behavior witnesses compiled and executed in Linux/amd64 Swift 6.1 release environment; fake APNs only |

Core classifier order differs from hosted: failure → suppress cancelled or
interrupted → succeeded → error tone → approval → input → done → quiet; some
unchanged transitions suppress. Core sender returns noConfig/noDeviceToken/
categoryDisabled/deduplicated/sent/tokenExpired/providerTokenExpired/failed,
or throws. Only successful identities are remembered, in memory. Do not merge
these claims with H-01–H-05.

### Scheduled agent wakeups

`agent.schedule` / `array_schedule_agent` persists a caller's own timer. At a
firing, the supervisor reserves the existing queued task run and delivers its
prompt through the normal queue. This is T-03 (quiet while queued/running), then
T-04/T-05/T-06 according to the actual turn; no timer-specific alert or recipient
is added. It also answers a held request through NOTIFY-03 when the queued turn
is accepted. Schedule/queue persistence failure leaves the outbox pending and
quiet for retry. Archived/settled agents, disabled workspace tools and explicitly
held queues do not execute a wakeup. Relaunch resumes only a queue consisting
entirely of this agent's acknowledged scheduled deliveries; ordinary user
follow-ups retain their relaunch hold. Native Claude Cron keepalive marks background membership unknown through HOST-05/T-02, keeping completion quiet while that work remains; it adds no sender or recipient.
Witness: `--agent-presence-check`, schedules section (queued delivery, cancellation,
and persisted outbox recovery); this does not claim APNs delivery or phone display.

### Agent-requested notification: `array_notify` (source only)

2026-10-29. Workspace op `agent.notify`, tool `array_notify` for pi and the
`array_workspace` MCP server (Claude, Codex). It adds no sender, no relay decision
path and no payload field: an agent's request becomes a task-ledger fact, and the
existing task policy (T-01…T-07) decides. The caller is the only subject; the
host derives its run. There is no target, recipient, device or alert text in the
request. The agent's message stays in its transcript; the request id the relay
sees is `notify-` plus a hash of agent and idempotency key. In the session preset
(no prompt): an approval prompt would wait on the Mac the user has left.

| ID | Trigger | Policy → recipient/surface → outcome |
| --- | --- | --- |
| NOTIFY-01 | `needs_input` from an agent mid-turn | Caller's bound run holds one request (pending needsInput, provider approvals still take precedence) → T-04: one attention alert naming that agent, through the outbox. Result `recorded` |
| NOTIFY-02 | The turn ends while the request is held | Run stays needsInput (`awaitingAnswer`), never succeeded, so no T-06 completion replaces the attention banner; same decision identity, so no second alert. Later runner stop/runtime error is ignored. A relaunch keeps the wait: it is a settled fact, not lost work |
| NOTIFY-03 | The agent's next accepted turn (user send, queued or readiness-held send, delegated message, accepted Array scheduled wakeup) | Answers it: the waiting run settles succeeded and the new turn joins the same task under it → T-03 quiet while it runs, then one T-06 for the whole task. Unsolicited/unknown provider work does not answer |
| NOTIFY-04 | A second `needs_input` in the same run, or any while waiting | `coalesced`; no ledger write, no new decision. Same idempotency key returns the cached result; same key with a different request is `idempotency_conflict` |
| NOTIFY-05 | `completed` | Never alerts: completion stays T-06 alone, so a child cannot announce its parent's task. Withdraws this turn's own held request if there is one. Result `coalesced` |
| NOTIFY-06 | Agent idle, tracking unavailable, or turn failed/stopped | `unavailable`, nothing recorded; a failed turn keeps T-05, a stopped turn drops the request |
| NOTIFY-07 | Result's `phoneDelivery` | From the last companion publication: `taskAlerts`, `noPairedPhone`, `relayWithoutTaskAlerts` (production v15 today: no phone alert), `unknown`. Apple acceptance and phone display are not claimed |

Mac-local surfaces are unchanged: a request is not a Mac banner or sound.

Witnesses: CoreChecks `--companion-task-ledger-check` (attention section),
app `--agent-notify-check` (production `dispatch` → supervisor → ledger),
`ContinuumRevivedRelayChecks` (ledger → wire → relay decision: one attention
alert across turn end and relaunch, quiet while answered, one completion).
Mutations reproduced RED: turn end treated as success (T-06 at turn end), the
answer opening a new task, and the handler recording without the ledger.

## Remaining product policy and desired end state

| ID | Trigger | Required decision |
| --- | --- | --- |
| NEXT-01 | Child succeeds; parent/task still active | Activity only |
| NEXT-02 | Parent settles, participating descendant active/queued/unknown | Defer completion; never infer task done |
| NEXT-03 | Root and all participating descendants settle successfully | One durable completion intent per task/run, after settle window |
| NEXT-04 | Child failure recoverable by parent | Activity/detail update; no automatic standalone failure interrupt |
| NEXT-05 | Human input/approval blocks task | One unresolved-request alert linking actual blocker; resolution cancels obsolete pending alert |
| NEXT-06 | Task terminal unrecoverable failure | One task failure, never relabeled success |
| NEXT-07 | Cancellation/interruption | No success alert; visible cancelled/interrupted state |
| NEXT-08 | Replay/reconnect/restart or repeated tool key | Durable dedupe; no second decision |
| NEXT-09 | New task using same agent | New task eligibility, separate from old descendants |
| NEXT-10 | Agent array_notify request | Implemented in source as NOTIFY-01…07 (needs_input, completed). Still proposed: opt-in progress milestones and agent-written alert text, which needs an explicit lock-screen privacy policy |
| NEXT-11 | User already viewing relevant agent | Update detail; suppress redundant foreground banner by default |
| NEXT-12 | Muted category/quiet-hours/budget exhausted | Record inbox outcome; suppress/defer according to explicit preference; attention policy must be documented |
| NEXT-13 | Revoked recipient / stale pairing | No future push or command authority |
| NEXT-14 | Unclassified event/reason/category | No guessed banner; explicit unsupported diagnostic; release gate fails for unclassified official producers |
| NEXT-15 | Mac disconnect/sleep or ambiguous task evidence | Stale/unknown status; never infer success; connection alerts remain opt-in |

Future decisions must record pathId, eventId, taskRunId, caller/root/subject agent
IDs, device identity, decision/reason, dedupe key, source sequence/timestamp and
delivery attempt IDs. Exclude secrets and transcript text. Agent-authored
lock-screen text requires a deliberate privacy contract. Request notification
permission according to existing workspace permission settings.

## Maintenance and verification

For every trigger/policy/recipient/surface/action change:

1. Update the affected stable IDs here, including quiet/error branches. Retired
   paths stay recorded as retired. Add source owner and behavioral witness.
2. Add RED→GREEN outcome checks through the production path. A source-string
   search or collapse-header assertion does not establish notification behavior.
3. Register behavioral witnesses in the matrix and read its actual summary.
4. Verify real-device behavior separately when transport/presentation changes.
5. Reconcile the official sender/category inventory with this map. No unclassified
   owned sender or policy branch may ship.

Audit coverage: searched owned source/iOS/scripts for UserNotifications requests,
APNs transports/delivery, category/action switches, badge writes, ActivityKit
requests, audio signal routing and diagnostic senders. The targeted gate rebuilds
the checks and relay executable; no real APNs sends or device acceptance are
performed. New witnesses in
RelayCoreChecks/RelayNotificationChecks.swift reproduced cancelled-as-success
and revoked-recipient eligibility before fixes, plus unknown-envelope and
repeated-event alert failures. They exercise every registered
hosted decision, old outcome suppression, malformed/unknown input, redacted
200/503/transport-failure traces, 410 invalidation, all recipient surfaces and
revocation across restart; v1 migration preserves credentials; accepted-event
dedupe survives restart, separate connections and concurrent senders, while
new source events remain eligible and failed/expired claims recover. The sender
census additionally mutates scanner input
to prove new sites, changed counts and unmapped IDs are rejected. Parent/task
aggregation at the host, non-alert retry and physical-device acceptance remain
owed. The source-only alert outbox now witnesses every OUT transition, atomic
rollback, v2 upgrade, restart recovery, recipient cooldown, token rotation,
supersession, corrupt ciphertext/context and uncertain-acceptance recovery.

Last executed gate: `scripts/run-matrix.sh --notifications` passed, reporting
4 legs (inventory, sender census, relay-core behavior, real loopback HTTP
integration). It also rebuilt the `continuum-relay` product. Full release matrix
and real TestFlight/APNs acceptance were not run. The invalid-exclude warning
for UserInputCardView.swift and existing NIO Sendable warnings remain outside
this change.

Outbox validation checkpoint (2026-10-29 04:22 UTC): final macOS notification
matrix **4 legs passed**, final Linux/amd64 Swift 6.1 notification matrix **2
legs passed**, with fresh release-suite execution. Both Linux suites also
passed under a 512 MiB memory limit with swap disabled. Frozen source, dependency
pins, RED HTTP recovery witness and gate logs are in
`.plans/96-companion-relay-validation/outbox/`. This source uses schema 3; it has
not been deployed, and no real APNs send or phone presentation was tested.

Deployed checkpoint: Fly release v15, 2026-10-29 03:24:54 UTC, same machine/volume,
fresh completed volume snapshot before update, 1/1 checks passing and public
health schema 2. Exact image/source digests and scope are recorded in
`.plans/96-companion-trustworthy-alert-to-agent.md`. This proves deployment and
migration startup. After the bounded payload fix, the existing Mac resumed
successful spatial/activity publications by 03:25:08 UTC. Working alert banners
were suppressed; Apple accepted liveactivity-start requests, while an expired
liveActivity token was invalidated on 410. Phone display remains unverified;
no synthetic phone notification was sent. Targeted Linux matrix also passed
2 reported legs with fresh release-suite execution. HTTP witnesses cover the
large paired-phone bootstrap and byte bounds described under PUB-04/PUB-05.

### Phone task detail source follow-up (not shipped)

IOS-03 now reads authenticated task.batch.v1 events through the existing relay poll, independently of the legacy activity demux. Relay receipt time survives replay; a higher cursor with a lower task revision cannot replace newer state. Unknown/restarted work stays visibly unconfirmed. The exact notification task shows succeeded/running/queued/blocked participants and links to unfinished agents; current conversation may include newer work and does not redefine the old task. Missing task history, absent agent, old agent-only payloads and unpaired/foreign-instance links have explicit unavailable paths. Freshness remains visible on detail. Silent background fetch (IOS-04) does not navigate. Cold launch buffers navigation only; it does not replay an approval or execute a reply.

Core --companion-agent-destination-check and Sync --companion-task-publication-check cover identity, old-task/new-agent isolation, unknown restart, receipt freshness and actual URLSession task-poll delivery. Relay integration checks inspect the persisted fake-APNs request's exact destination. Matrix registration is required; source wiring alone does not prove cold-launch/foreground phone rendering. Text reply remains unimplemented: current relay command capabilities accept approval/stop only, and hosted per-phone encryption/authoritative session ACK require a new contract.

### BOARD-COMMENT-AGENT — card thread delivery

Implemented by `BoardRuntime.configureCommentDelivery` → `BoardCommentDelivery`
→ `AgentSupervisor.accept`. A durable human comment targets all assigned locally
managed agents and same-project @UUID/@display-name mentions. Agent-written
comments target only explicit mentions; unmentioned progress stays quiet for
co-owners, preventing ownership alone from fanning replies into new turns. The author's own
agent is suppressed (`quiet_self`). Assignment and mention recipients are unioned
by agent ID, so each receives at most one delivery per comment. An empty
recipient set is quiet. Duplicate commits and history replay are
quiet; edits/deletes never dispatch. Later thread Undo, edits or deletion do not
retract an already accepted turn or queue item. Validation or persistence failure
produces no delivery. Comments remain durable if delivery fails.

Idle targets receive `sendPrompt`; busy/starting targets receive the durable
composer `queue`, without interruption. A project-scoped per-agent chain-depth
limit (six) survives queued turns and resets for recipients of a human comment.
This is a depth limit for explicit mention chains, not a total-turn budget for
a root comment. Above the cap: `quiet_chain_limit`. Archived/missing/remote targets: `unavailable`.
Admission failures are logged with the stable path ID and `failed_<reason>`;
there is no automatic retry. The thread itself remains the readable record.
The payload contains board/card IDs, a title capped at 240 characters (with an
ellipsis when shortened), the complete new
comment (at most 8192 UTF-8 bytes) and three earlier comments bounded to 400
characters each, with an explicit continuation marker. Resulting turns retain
the existing MAC-01/MAC-03/MAC-08 status and
attention policies. This path adds no independent phone push, sound or focus
change. Portal guests receive the committed snapshot thread read only; they do
not trigger delivery. Cards open the thread through the existing task-details
action; delivered prompts use the existing agent transcript/message surfaces.

Witness: `--board-comments-check` covers multiple assigned recipients deduplicated
against repeated UUID/name mentions (including one actual queue entry per busy
owner), persistence/reload, additive assignment and targeted/clear-all
unassignment, visible owner names in both appearances, assigned delivery, busy queueing,
self suppression, three-owner unmentioned agent comments producing zero turns/queue
entries, explicit co-owner mention delivery, mention-chain suppression,
persistence/Undo and guest rendering.


For **SRC-01**, delegate-and-move-on guidance and the host's delegation-result
`coordinationNote` tell a lead to continue independent work or end its turn,
with short dependency waits only. With wakes enabled, the completion batch
holds up to eight seconds only while the lead is idle and another associated
helper is running. Busy leads queue promptly and the last helper is eligible
immediately. A refused admission retains the batch for an eight-second retry;
a collect-channel recipient (0.7.44) is never woken and collects. Helper report
content is unchanged. This prepares a timing/payload change only; activation
and final turn/message-count acceptance require the repaired exactly-once
foundation at integration. No new alert sender, recipient or tap behavior.


For **SRC-01**, busy helper results now enter the existing held-steer path
under the same durable wake ID, after the recipient/turn collection lease and
queue-before-commit transaction. Queue admission remains the custody handoff;
`delivered/via=wake` in the helper journal does not mean model consumption.
An open tool boundary admits the attributed plain text into the current turn;
if that turn ends before handoff, the same queue entry starts one follow-up.
User steers precede helper results, including a user steer arriving during the
handoff actor hop. Idle leads retain the conditional eight-second batching.

The queue file retains handed-off inputs with an in-flight marker. Claude's
replay and Pi's queue drain remain their application receipts. Codex now uses
`userMessage.clientId` matching the submitted `clientUserMessageId`, thread and
turn from `item/started` or `item/completed`; its RPC response alone is inert.
This observes insertion into provider conversation history, not model sampling
or a provider disk-fsync guarantee. A helper follow-up retains queue custody
until its runner starts the admitted next turn. Repeated/foreign/old-turn
receipts cannot settle another input. Receipt storage failure retains custody
and retries settlement. A refused handoff leaves the same entry held.

A relaunch with an unfinished handoff exposes held uncertain work and pauses
automatic execution. A Stop or a session that exits with a steer still in
delivery returns it HELD and pauses after Stop (0.7.44): the process is gone, and
any application would have produced its receipt first. A paused queue holds only
its next turn; it never blocks handing a steer into a running turn, so a user's
steer always reaches it (uncertain steers stay out through the store's own rule). The existing
queue rail says “Unconfirmed; retry may repeat”; explicit Resume/Send-now permits
retry and may repeat provider work if the missing receipt hid application.
There is no silent exactly-once model-consumption claim. A collect-channel
recipient (0.7.44) is never woken; its collection keeps the leases and receipts.
No new alert sender, recipient, sound or tap action. Behavioral witnesses are
in the matrix-registered `--helper-completion-check`, with correlated Codex
receipt parsing in the existing Core `--codex-appserver-runner-check` arm.

## Repository developer tooling (outside app notification scope)

| ID | Trigger | Policy / recipient / delivery | Action / quiet and failure outcomes | Coverage / limitation |
| --- | --- | --- | --- | --- |
| DEV-01 | A gate of a new integration head finishes (hourly LaunchAgent check, or a run by hand), including a caught setup/build failure | Developer tooling: `scripts/nightly-gate.sh` invokes `osascript` once; recipient Dylan only, in his logged-in macOS session; title “Array nightly gate”, payload “Green, candidate built”, “Green, candidate FAILED” or “N red” plus 12-character commit prefix | No tap action or retry. Lock contention, an already-gated head, `--awake`, `--ship-base` and `--latest-green` are quiet, as is `ARRAY_NIGHTLY_NOTIFY=0` (witness fixtures); failures before result creation send nothing. Delivery errors go to `notification.log` and do not alter gate results; Focus may suppress presentation | Sender census maps the invocation; actual OS presentation is not witnessed. No phone delivery or Array state mutation |
