# Agent providers

Two distinct ways Array runs an agent — don't conflate them:

## 1. CLI tiles (claude, codex, agy)

A terminal tile running the CLI interactively (`LaunchProfileRegistry`
profiles `claude` / `codex` / `agy`). The CLI owns everything: its login (OAuth in
its own flow), its model choice (`/model` inside claude), its session. Array
contributes the augmented PATH (`ToolEnvironment` — Finder launches see
user-level installs) and state readers that observe the running CLI to drive
tile status. Verification is behavioral: the CLI starts and talks. Array
never parses provider auth state — an explicit v0 decision (go-live doc,
Phase 4).

## 2. Managed agent tiles (strict harness ownership)

Headless runs are owned by the `AgentHarness` persisted on each `AgentRecord`:
Claude Code constructs only `ClaudeAgentRunner`, Codex constructs only
`CodexAgentRunner`, Gemini constructs only `GeminiAgentRunner` (a persistent
`agy acp` session from Google's Antigravity CLI: JSON-RPC 2.0 over stdio,
`array_workspace` MCP via ACP `mcpServers`, readiness from `agy models`), and
Pi constructs only
`PiAgentRunner`. Availability and
authentication validate that selection; they never route to a different CLI. Settings
seed new records only, while existing agents keep their harness across relaunches.

Each harness owns its catalogue, display names, context windows, readiness, session
format, transcript reader, auth/config, telemetry and side channels. Pi therefore
retains role `--tools` and spawn observations even when it runs an
`openai-codex/*` model. Provider auth is always the selected CLI.s own login —
never API keys (owner rule).

- **Model catalogue**: `AgentModelCatalog` publishes immutable per-harness snapshots. Pi membership comes only from its bounded `--list-models` probe; Claude and Codex use their authenticated native catalogues. Production never flattens them for selection. QA fixtures are deterministic presentation seeds, not authentication evidence.
- **Readiness**: `pi auth check --provider X --json --no-refresh` and `claude
  auth status --json`, surfaced as onboarding rows.
- **Permissions**: a headless run has nobody to answer a CLI permission
  prompt, so every managed agent runs with full access. Claude gets
  `--permission-mode bypassPermissions` on fresh, resumed and forked
  sessions (`ClaudeAgentRunner.processArguments`); Codex gets
  `sandbox_mode=danger-full-access` + `approval_policy=never` on its launch,
  thread and turn requests. Array's workspace grants (Free / Ask first) are a
  separate layer that still gates Array's own tools.

### Compliance — why local claude spawning is safe

Anthropic's enforcement (2025-26 ban wave) targeted third-party harnesses that
EXTRACT the subscription OAuth token and call the API themselves with spoofed
client headers (opencode-style) — pi's anthropic path is an API route, but pi
holds its own credentials, not ours. **Spawning the real `claude` binary
locally under the user's own login is the sanctioned pattern** — Anthropic's
own recommended workaround, and what Conductor/Crystal/claude-squad do
unbanned. Array's guardrails, kept deliberately: never touch or read the
credential/keychain token; never set `ANTHROPIC_API_KEY` or spoof headers;
never override `HOME` (it relocates the keychain lookup — the CLI would report
"not logged in"); one human user per login; let the binary self-identify and
keep its telemetry. Same posture applies to codex under a ChatGPT login (more
permissive). See the full research in
[.plans/01-provider-cli-backends.md](../../.plans/01-provider-cli-backends.md).

## Onboarding surface

The Environment Setup panel (first run + Help menu) probes: claude + Claude
Code auth, codex, pi (install guidance), per-provider pi auth (CLI login
guidance), tmux, git CLT. `OnboardingPanel.liveProbes` is the single source.

## Still open

- **codex CLI backend** — `codex exec --json`, same pattern, lower priority
  (no teammate uses codex). Plan:
  [.plans/01-provider-cli-backends.md](../../.plans/01-provider-cli-backends.md).
- **Formal `ManagedAgentBackend` protocol** — the two runners share the
  `AgentRunning` seam today; a richer backend protocol (model listing, auth
  readiness) is the tidy-up once codex lands.
- **Approval flow** — both backends run without a tool-approval dock in the
  headless tile (claude `--permission-mode bypassPermissions`, codex full
  access, pi role tools).

## Managed mode on Gemini

A top-level Gemini agent is a Managed lead when Managed mode is on, like Claude
Code and Codex; its helpers and every Pi agent stay Free
(`AgentManagedModeConfig.mode`). agy has no hooks, so the lead brief
(`ManagedLeadHookState.brief`) rides the session's
`_meta.antigravity.systemPrompt.append` after the workspace guidance
(`AgentSupervisor.geminiRunnerConfig`), only for a lead whose launch-time mode is
Managed. A mode switch marks the idle `agy acp` process for restart, so the next
turn resumes the same session from a new process carrying the new mode's text.
Claude-only parts (task chooser, always-loaded tools, Duckherd, strict lead) do
not apply. Witness: `--managed-mode-gemini-check`.

**Edit blocking is not covered.** A Gemini lead is told it cannot edit; nothing
stops it. Claude denies edit tools natively and Codex through its PreToolUse
hook. agy has no hook, and Array launches `agy acp --dangerously-skip-permissions`.
Dropping the flag and answering `session/request_permission` with `reject_once`
for edit tools is not proven offline: the only captured agy permission frame
(agy 1.5.26 fixture) is for an MCP tool, raised even with the flag on, which the
flag's own help ("Auto-approve all tool permission requests") does not predict;
no edit-tool permission frame has ever been captured; and shell writes through
`run_command` would bypass a tool-name deny, as they did for Claude before its
sandbox. A deny that might not hold is not shipped (compare `ManagedStrictLead`
on Codex).

## Cross-harness delegation

`array_delegate` accepts optional `harness` (`Claude Code`, `Codex`, `Gemini`, `Pi`) and
`model`. With neither, the child inherits the parent's harness and model. A
new harness without a model uses that CLI catalogue's `seedModel` (its reported
default, or its first listed model). Explicit models must be exact, fully
qualified entries in the selected harness's live catalogue. Gemini's catalogue
groups `agy models`' effort variants: agy's `gemini-4-neon-medium` is model
`google/gemini-4-neon` with `effort` `medium`. `provider` remains
a legacy alias; conflicting selectors are invalid requests.

The API returns structured `unsupported` errors before creation for uninstalled,
signed-out, checking or unavailable harnesses, unknown models, and fresh
account-wide exhausted usage windows with future resets. Missing quota telemetry
is unknown; model-specific windows do not establish account-wide exhaustion.
No selection silently falls back to another CLI. Runner-reported failures after
creation remain visible through the child's transcript and operation result.

Children use the supervisor's existing spawn path, caps, parent link, tools,
grants, transcript chip, result handle and tile attachment, regardless of their
parent's harness. `array_message_agent` and MCP `wait_agents` resolve by agent
identity and operation handle. The offline
`--workspace-api-cross-harness-delegation-check` drives the production mount and
workspace API with catalogue fixtures and scripted runners; it performs no real
model turns. The shared pi/MCP tool catalogue describes these selectors to every
harness.

Live delegation acceptance is separately opt-in and spends real provider usage:
`ARRAY_DELEGATION_LIVE=1 scripts/check-cross-harness-live.sh`. It is never part of
the default matrix. It mounts an isolated workspace without opening a window and
uses the production supervisor, runner factory and workspace MCP host with the
user's signed-in CLIs. Catalogue membership is live-probed; named Haiku/mini
models are preferred when offered. Exact catalogue ids can be selected using
`ARRAY_DELEGATION_LIVE_CLAUDE_MODEL` / `ARRAY_DELEGATION_LIVE_CODEX_MODEL` /
`ARRAY_DELEGATION_LIVE_PI_MODEL`. Add `ARRAY_DELEGATION_LIVE_PI=1` for Claude → Pi.
`ARRAY_DELEGATION_LIVE_OUT` chooses the evidence directory. The witness requires
actual child replies, parent tool calls and answers, selected record identities,
and delegation chips; a cross-harness follow-up asks the child's own runner for
a second answer. Missing auth, unavailable models and exhausted usage fail visibly.

## Adding a harness

Gemini shipped in 0.7.69 with Managed mode still limited to Claude Code and
Codex. Each feature chose its harnesses with a hand-written list
(`harness == .claudeCode || harness == .codex`), so leaving Gemini out broke no
build and turned no check red.

Feature decisions now live in one table: `AgentHarnessCapability` and
`AgentHarness.support(_:)` in
`Sources/ContinuumRevivedCore/Agents/AgentHarnessCapabilities.swift`. Each entry
is an exhaustive `switch` with no `default:`, so a new `AgentHarness` case does
not compile until every feature is decided for it. A feature it does not get
returns `.unsupported("reason")`, never a bare false. Code asks the table
(`harness.supports(.managedLead)`) and never lists harnesses itself. Text that
names the delegate targets is generated from it
(`AgentHarness.delegateTargetPhrase`). The exception is
`array-workspace-tools.json`, which pi also reads, so it stays static and the
parity leg checks it.

Runner plumbing stays with the runner: argv flags, transcript formats, hook
payloads, session-file locations. Where that plumbing `switch`es over
`AgentHarness`, list every case instead of using `default:`.

To add a harness:

1. Add the case. Fix every compile error by deciding each capability, the lead
   brief channel, `HelperDefaultTier.costClass` and
   `HarnessParityChecks.fixtureCatalogue`.
2. Add its name to the `array_delegate` `harness` enum and guideline in
   `array-workspace-tools.json` if it is a delegate target.
3. Run `.build/debug/Array --harness-parity-check` in isolated state. It
   iterates `AgentHarness.allCases` and drives the real surfaces: Managed policy
   and the supervisor's effective mode, the SessionStart brief and edit-deny
   hook, the workspace MCP gate, accounts and Settings account rows, the
   Terminal face, delegation through the workspace API, the delegate schema as
   the MCP binary serves it and as the JSON file holds it, the generated text,
   and the New Agent palette. It prints a harness × surface table and fails on
   any undecided cell or any surface that disagrees with the table.

The harness is done when that parity table is fully decided and the leg is
green, not when its runner works.

## Scheduled wakeups

Claude's native `CronCreate`, `CronDelete`, `CronList` and `ScheduleWakeup`
acknowledgements feed the runner's background-work state. A live native timer
keeps its idle process; deleting its last job permits normal reaping. A process
exit clears these process-local facts. Native jobs are not migrated into Array's
timer table, and a session-only native timer still depends on that CLI process.

For future work that must survive app relaunch, use `array_schedule_agent`
(`agent.schedule`) with `op: create`, a stable `idempotencyKey`, `prompt`, and
`intervalSeconds` (60–2592000), an ISO 8601 `runAt`, or both. `list` returns the
caller's own schedules; `delete` with `scheduleId` cancels future and queued
wakeups without interrupting a turn already running. Completed one-time jobs
remain listed until deleted. Create only in response to the user's request for
future work. Do not create a native timer for the same work.

The supervisor owns the clock and a private persisted outbox in channel-specific
app support. A stable delivery ID enters the existing durable message queue;
the outbox receipt must commit before the queue can drain it. Restarts retry
that same ID, including a quit between queue commit and receipt commit. A stopped
session starts through normal queue delivery. Missed recurring intervals
coalesce, with at most one queued wakeup per schedule. Array must be running to
fire; overdue work is considered after relaunch. Queues deliberately held by Stop
or containing ordinary user follow-ups after relaunch keep their holds. Disabled
workspace tools, settled/archived records and Terminal face defer delivery.
Persistence failure leaves the outbox pending for retry. The task/notification
paths are documented in `notification-paths.md` (T-03, NOTIFY-03).

Witness: `scripts/run-matrix.sh --agent-schedules` runs the schedules section of
`--agent-presence-check`, also included in the normal presence/full gates. The
native fixture is a redacted pair of real 2.1.316 production transcript tool
frames; its capture provenance is beside the fixture.
