import ContinuumRevivedAgentUI
import CryptoKit
import Foundation

// Ticket: docs/38-tickets/90-agent-ux/P2A.1-agent-record.md
//
// THE AGENT IS THE ENTITY; A TILE IS ONE VIEW OF IT (locked decision, _RUNBOOK.md).
//
// Today an agent's identity *is* its `tileId`, which already costs three real
// failures in this codebase:
//   · `ZoneHydrationBudgetConfig` (max 4 live zones) is a CANVAS LAYOUT budget,
//     so an agent past it silently freezes;
//   · `ZoneRuntimeBudgetConfig.closeOnZero` tears observers down for
//     non-current workspaces;
//   · relaunch rebuilds an empty tile, because the tile is the agent's only home.
// `AgentRecord` is the home that outlives the view. `tileId` moves from being
// identity to being a nullable VIEW BINDING (`nil` == headless).
//
// I5 (sync-boundary purity, locked-decisions D3): this record is HOST-BOUND and
// MUST NOT cross the sync boundary. `cwd` and `worktreeBranch` are host paths /
// host git state. It is the sibling of `ManagedAgentSessionRecord`, which the I5
// comment in `AgentActivityEvent.swift` names as the correct home for
// host-bound fields. `AgentRecordChecks` proves the taint scanner flags an
// encoded record for every host-path prefix the scanner knows. Stated precisely,
// because the weaker version of this claim is a trap: the scanner recognises a
// host path by PREFIX, so it is a BACKSTOP for the common case, not a proof that
// no `AgentRecord` can ever cross. The guarantee is that nothing publishes this
// type — P2A.2 owns the store that must keep it that way.

/// Stable identity of an agent, independent of any tile that happens to render it.
///
/// Encoded as a bare UUID (single-value container), not as `{"rawValue": …}`:
/// the wire form of an id should be the id, so an `AgentID` key is readable in
/// a persisted record and re-typing a `UUID` field as `AgentID` later is not a
/// format break.
public struct AgentID: Hashable, Codable, Sendable {
    public let rawValue: UUID

    public init(rawValue: UUID) {
        self.rawValue = rawValue
    }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Bounded, host-local material for a delegated helper's title. Presence also
/// distinguishes a current record from one whose machine label could have been
/// written under the old manual source.
public struct AgentHelperNamingContext: Codable, Equatable, Sendable {
    public var brief: String?
    public var providerHint: String?

    public init(brief: String? = nil, providerHint: String? = nil) {
        self.brief = brief
        self.providerHint = providerHint
    }
}

/// A rename the agent has not heard about: the name it last knew, the name it
/// has now, and who changed it, as the agent should read it ("by the user").
public struct AgentTitleNotice: Codable, Equatable, Sendable {
    public var from: String
    public var to: String
    public var by: String

    public init(from: String, to: String, by: String) {
        self.from = from
        self.to = to
        self.by = by
    }
}

public enum AgentDisplayNameSource: String, Codable, Sendable {
    /// The shared sentinel is the only title the supervisor may replace
    /// automatically.
    case sentinel
    /// A person chose or renamed the title.
    case manual
    /// The title came from a user's prompt and is therefore tainted at sync
    /// boundaries even after it has been shortened for the sidebar.
    case prompt
    /// The title came from a ticket/queue source. Keep this provenance separate
    /// from prompt text so the companion projection can scrub either automatic
    /// source without guessing from the rendered words.
    case sourceItem
    /// The title was derived from the parent's human-facing name and a stable
    /// child ordinal. It is still automatic text at the sync boundary: a parent
    /// name may itself have come from a prompt or source item.
    case parent
    /// The provider CLI's own conversation title, read from its session store —
    /// today that is claude's `ai-title` line. It is a MODEL-AUTHORED SUMMARY of
    /// the conversation, not a slice of the user's text, which is what makes it
    /// a better subject line than any prefix of a first prompt.
    case harness
    /// A model was asked, on this conversation, for a short name for it.
    case generated
    /// An agent supplied a validated delegation title or named an agent on
    /// its own initiative through `agent.update` with `nameIntent: proactive`. It
    /// outranks every automatic namer, so the titler never undoes it, and a
    /// person's rename still replaces it.
    case agent
    /// An agent set this name because it was explicitly asked to — by the user
    /// in conversation, or by another agent (`nameIntent: requested`). Like
    /// `.manual`, it is a name somebody chose, so a later PROACTIVE rename may
    /// not replace it; unlike `.manual`, an agent wrote it.
    case requested

    /// How strong a claim this provenance has on the title.
    ///
    /// An automatic namer may replace a title only when its own authority is at
    /// least as high — never `.manual`, which is absolute. This is the whole
    /// mechanism that lets a good name arrive LATE. Before it, `.prompt` was
    /// terminal: the funnel demanded the sentinel, so the first thing that ever
    /// named an agent was also the last, and an agent whose work pivoted kept
    /// the opening words of its first prompt forever.
    ///
    /// Equal authority replaces deliberately: `.harness` tracks a conversation
    /// that is still moving, and a second explicit Generate Name must be able to
    /// supersede the first.
    ///
    /// NOTE that this is NOT the order `resolveDerivedDisplayName` seeds in.
    /// Seeding asks "which candidate best describes this agent right now", and
    /// there a prompt beats a ticket id. Authority asks "may this be replaced",
    /// and there `.sourceItem` ranks near the top: it is the one automatic source
    /// a CALLER chose for this specific agent rather than derived from text. For
    /// an overnight ticket loop the ticket id *is* the name, and quietly
    /// upgrading `P4.5-generated-name-oneshot` to some prettier prose would lose
    /// the only key that ties the row back to the queue.
    public var authority: Int {
        switch self {
        case .sentinel: return 0
        case .parent: return 1
        case .prompt: return 2
        case .harness: return 3
        case .generated: return 4
        case .sourceItem: return 5
        case .agent: return 6
        case .requested: return 7
        case .manual: return .max
        }
    }

    /// Whether this title was chosen by a person. Everything else is a proposal
    /// some later, better proposal may replace.
    public var isManual: Bool { self == .manual }

    /// Whether somebody deliberately chose this title, so an agent's own
    /// initiative may not replace it: typed by a person, or set on an explicit
    /// request. An explicit request may still replace either.
    public var refusesProactiveRename: Bool { self == .manual || self == .requested }

    /// The workspace API's coarse vocabulary for where a name came from, so an
    /// agent can follow the proactive-rename rule without learning every namer.
    public var workspaceAPINameSource: AgentNameSource {
        switch self {
        case .manual: return .user
        case .requested: return .requested
        case .agent: return .agent
        case .sentinel, .prompt, .sourceItem, .parent, .harness, .generated: return .automatic
        }
    }
}

/// `AgentDisplayNameSource` as the workspace API reports it.
public enum AgentNameSource: String, Codable, Sendable {
    /// The user typed it in Array. Only an explicit request may replace it.
    case user
    /// An agent set it because it was explicitly asked to.
    case requested
    /// An agent chose it on its own initiative.
    case agent
    /// Array derived it (the prompt, the CLI's own title, a generated name).
    case automatic
}

/// The result of the one precedence ladder used by every derived spawn path.
/// Keeping the source beside the rendered value is what lets local presentation
/// be useful without allowing prompt/source/parent text into the companion payload.
public struct AgentDisplayNameProposal: Equatable, Sendable {
    public let name: String
    public let source: AgentDisplayNameSource

    public init(name: String, source: AgentDisplayNameSource) {
        self.name = name
        self.source = source
    }
}

/// The compare-and-swap token for one automatic name proposal.
///
/// `expectedName` is captured when the proposal starts, not when it finishes.
/// The request id prevents an older completion from winning after a newer request
/// superseded it; the expected name prevents any other name mutation from being
/// overwritten even if that mutation did not come through the supervisor's
/// request path. It is persisted with the host-bound record so a restored record
/// never loses the ownership marker that a completion must prove.
public struct NamingRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let expectedName: String

    public init(id: UUID = UUID(), expectedName: String) {
        self.id = id
        self.expectedName = expectedName
    }
}

/// The non-persisted activity facts needed to classify one record at read time.
/// Lifecycle itself is intentionally absent: callers carry raw record fields plus
/// these observations into `AgentRecord.lifecycle` for each read.
public struct AgentLifecycleFacts: Equatable, Sendable {
    public var attentionIsYours: Bool
    public var hasLiveRunner: Bool
    /// Blockers projected from descendants. This is observation input, not a
    /// persisted lifecycle value; the builder supplies it before deriving the
    /// parent's lifecycle so the child rollup cannot disagree with settlement.
    public var descendantBlockers: LifecycleBlockers
    /// A prompt accepted by the runtime but not yet adopted by a turn. This is
    /// bounded on both sides of `now` so a peer clock cannot pin a row forever.
    public var unadoptedPromptAt: Date?
    public var graceWindow: TimeInterval
    /// The record names a tile that no workspace document (and no live canvas)
    /// holds. Observation, never persisted: the caller that loaded every canvas
    /// says so, and a tile that comes back (a recovered zone) makes it false again.
    public var tileUnreachable: Bool

    public init(
        attentionIsYours: Bool = false,
        hasLiveRunner: Bool = false,
        descendantBlockers: LifecycleBlockers = .unblocked,
        unadoptedPromptAt: Date? = nil,
        graceWindow: TimeInterval = 30,
        tileUnreachable: Bool = false
    ) {
        self.attentionIsYours = attentionIsYours
        self.hasLiveRunner = hasLiveRunner
        self.descendantBlockers = descendantBlockers
        self.unadoptedPromptAt = unadoptedPromptAt
        self.graceWindow = max(0, graceWindow)
        self.tileUnreachable = tileUnreachable
    }

    public func hasUnadoptedPrompt(now: Date) -> Bool {
        guard let unadoptedPromptAt else { return false }
        let distance = now.timeIntervalSince(unadoptedPromptAt)
        return distance >= -graceWindow && distance <= graceWindow
    }

    /// The one blocker set consumed by both lifecycle classification and the
    /// settle action guard. The bool named `attentionIsYours` is deliberately a
    /// pending-human-request fact here, never the inbox's unread mark. Descendant
    /// blockers join through the same union as own blockers before either
    /// consumer sees the set.
    public func lifecycleBlockers(now: Date) -> LifecycleBlockers {
        var blockers = LifecycleBlockers.unblocked
        if attentionIsYours { blockers.insert(.pendingInput) }
        if hasLiveRunner { blockers.insert(.sessionRunning) }
        if hasUnadoptedPrompt(now: now) { blockers.insert(.queuedTurn) }
        return blockers.includingDescendants([descendantBlockers])
    }

    /// One blocker list, shared by classification and the settle action guard.
    public func blocksSettlement(now: Date) -> Bool {
        lifecycleBlockers(now: now).isBlocking
    }
}

public enum AgentTranscriptAvailability: String, Codable, Equatable, Sendable {
    case unavailable
    case readOnly
    case full
}

/// Honest feature negotiation for local and provider-observed agents. These
/// flags describe what Array can do now; adapters may upgrade the same record
/// later without changing its durable `AgentID`.
public struct AgentCapabilities: Codable, Equatable, Sendable {
    public var transcript: AgentTranscriptAvailability
    public var observesStatus: Bool
    public var canStop: Bool
    public var providerObserved: Bool
    public var locallyManaged: Bool

    public init(
        transcript: AgentTranscriptAvailability,
        observesStatus: Bool,
        canStop: Bool,
        providerObserved: Bool,
        locallyManaged: Bool
    ) {
        self.transcript = transcript
        self.observesStatus = observesStatus
        self.canStop = canStop
        self.providerObserved = providerObserved
        self.locallyManaged = locallyManaged
    }

    public static let managed = AgentCapabilities(
        transcript: .full,
        observesStatus: true,
        canStop: true,
        providerObserved: false,
        locallyManaged: true)

    public static let observedReadOnly = AgentCapabilities(
        transcript: .readOnly,
        observesStatus: true,
        canStop: false,
        providerObserved: true,
        locallyManaged: false)
}

/// Execution discipline, independent of the CLI that owns the record.
public enum AgentMode: String, Codable, CaseIterable, Sendable {
    case free, managed
}

public struct AgentRecord: Codable, Equatable, Sendable {
    /// v2 separates registered project, concrete checkout/worktree, logical
    /// Home, and observed Where. Legacy `cwd` remains encoded as a compatibility
    /// launch mirror while old records migrate it into all three path roles.
    public static let currentSchemaVersion = 2
    /// Compatibility spelling for callers that need the sentinel beside the
    /// record. The literal itself lives in `AgentName`, once, in AgentUI.
    public static let defaultAgentName = AgentName.defaultName

    /// Decode-forward version marker, per `TerminalSessionDescriptor`'s precedent.
    public let schemaVersion: Int
    public let id: AgentID
    /// User-facing and renameable. NOT an identifier — see `role`.
    public var displayName: String
    /// Provenance is local bookkeeping: prompt/source/parent-derived names are
    /// replaced by the sentinel before `AgentInventory` constructs a companion
    /// snapshot.
    public var displayNameSource: AgentDisplayNameSource
    /// One in-flight automatic proposal, or nil when a human rename (or a
    /// completed proposal) owns the title again.
    public var namingRequest: NamingRequest?
    /// Id matching a `.pi/agents/<role>.md`. An id, never shown as a title.
    public var role: String?
    /// Strict owner of runner, catalogue, transcript and provider side channels.
    /// Optional only for decoding legacy records; every new record supplies it.
    public var harness: AgentHarness?
    /// Execution discipline; old or unrecognized values decode as free.
    public var mode: AgentMode
    /// Fully-qualified model id — the exact catalogue entry, per P0.10's
    /// `AgentModelConfig` (a prefix lets Pi's fuzzy matcher choose silently).
    public var model: String
    public var thinking: String
    /// Legacy compatibility/launch mirror. New location-aware code uses
    /// `checkoutRoot`, `homeRelativePath`, and `lastObservedWhere`.
    public var cwd: String
    /// Registered project root at creation time. `projectId` remains the stable
    /// identity; keeping the root makes stale/missing registry state visible.
    public var projectRoot: String?
    /// Concrete main checkout or agent-specific worktree root.
    public var checkoutRoot: String
    /// Logical Home relative to `checkoutRoot`; nil means checkout root.
    public var homeRelativePath: String?
    /// Last observed runtime working directory. It may be deeper than Home or
    /// outside it; Array surfaces that relation rather than correcting it.
    public var lastObservedWhere: String
    /// Provider/git worktree identity when one exists independently of branch.
    public var worktreeId: String?
    /// Branch checked out in that worktree, when the agent owns one (P2C).
    public var worktreeBranch: String?
    public var projectId: UUID?
    /// Set by the orchestrator when this agent was spawned by another (P2D).
    public var parentAgentID: AgentID?
    /// Set when a lead retried this helper with a fresh agent (`retryOf` that
    /// could not continue this one's session): the replacement's id. This
    /// agent's queue was cancelled and its usage pause dropped; surfaces fold
    /// it into the replacement.
    public var supersededBy: AgentID?
    public var capabilities: AgentCapabilities
    /// The durable slot this child owns in its parent's name space. It is
    /// assigned at spawn, including for children whose final name uses a higher
    /// precedence rung, so a later ordinal fallback can never reuse a learned
    /// sibling number after deletion.
    public var parentRelativeOrdinal: Int?
    /// The next unused child slot for this parent. It is persisted on the parent
    /// rather than recomputed from current siblings, because archiving a sibling
    /// must not renumber the names a human has already seen.
    public var nextChildOrdinal: Int
    /// P2D.6 — the queue item this agent was fanned out FOR, if any (a Linear
    /// row's `identifier`, e.g. `ENG-214`). Stored rather than kept in a runtime
    /// map because the mapping has to survive a relaunch: without it an agent
    /// that finishes after the app restarts has nothing to check off. An
    /// identifier the source surface already shows, so it is not new exposure.
    public var sourceItemId: String?
    /// The `toolCallId` of the `spawn_agent` call that created this child, when
    /// the parent's extension can collect the result (`wait_agents`). Distinct
    /// from `sourceItemId` on purpose: that field feeds fan-out completion and
    /// the naming ladder, and a pi tool-call id must reach neither. Written by
    /// `handleSpawnRequest`, read at the child's terminal `turnCompleted` to
    /// address `<parent cwd>/.array/spawn-results/<handle>.json`. Optional and
    /// decode-tolerant — the `snoozedAt`/`sourceItemId` convention, no schema
    /// bump.
    public var spawnResultHandle: String? = nil
    /// Host-owned original brief and git baseline for retry handoffs.
    public var delegationContext: AgentDelegationContext? = nil
    public var helperNaming: AgentHelperNamingContext? = nil
    /// CX-01 (§14.1): whether this agent may use Array's workspace tools
    /// (bounded self context, open/reveal within its own checkout). Persisted
    /// POLICY, read by the host grant table; the model can neither read nor
    /// assert it. Legacy records decode `false` — nothing migrates silently.
    /// Lives on the record, not on `AgentCapabilities`: that struct falls back
    /// to `.managed` on ANY decode failure, so a new field there would reset
    /// legacy capabilities.
    public var workspaceToolsEnabled: Bool = false
    /// The agent's identity colour: a `ZoneColorConfig.palette` NAME, never a
    /// colour value, so the tile, the sidebar and anything later share one
    /// vocabulary with zones and the tint stays outside `DesignTokens` exactly as
    /// a zone's does. nil — the default — is no colour. Optional and
    /// decode-tolerant, no schema bump: the `snoozedAt` convention.
    public var identityColor: String? = nil
    /// Plan 110: the agent's chosen character, by the character's NAME in the
    /// selected set, overriding the pick hashed from its id. A name, not an
    /// index, so it survives a set being edited; a name the set no longer has
    /// falls back to the hash. nil — the default — is the hashed pick.
    public var characterName: String? = nil
    /// Host-assigned once; survives pack changes and restarts.
    public var automaticCharacterIndex: Int? = nil
    /// A title change somebody other than the agent made, not yet told to it.
    /// Its next turn carries one context line and clears it; renames before
    /// then collapse into one, keeping the name the agent last knew.
    public var pendingTitleNotice: AgentTitleNotice? = nil
    public var createdAt: Date
    /// Metadata activity: the store hears this for every runtime event. It is
    /// intentionally not an auto-settle input.
    public var lastActivityAt: Date
    /// The most recent prompt accepted by the agent. This is one of the two
    /// real-activity stamps used by auto-settle; metadata writes never update it.
    public var latestPromptAt: Date?
    /// The most recent turn start. This is the second real-activity stamp used by
    /// auto-settle; a turn ending does not keep quiet work alive.
    public var latestTurnAt: Date?
    /// The most recent failed run signal, used by snooze's derived raised hand.
    public var failedAt: Date?
    /// The most recent completed run, used both by the raised hand and the read
    /// watermark. A missing value is a legacy/no-history record, not activity.
    public var runCompletedAt: Date?
    /// Honest terminal result plus a per-agent monotonic sequence. Optional for
    /// legacy records because `runCompletedAt` did not retain the outcome.
    public var latestTerminalEvent: AgentTerminalEvent?
    /// Desktop-local acknowledgement. This never enters companion inventory.
    public var acknowledgedTerminalSequence: UInt64
    /// Desktop-local read watermark. It is persisted for this device only and is
    /// never part of a companion payload.
    public var lastVisitedAt: Date?
    /// VIEW BINDING, NOT IDENTITY. `nil` means the agent is headless — running
    /// with no tile rendering it. Closing a tile clears this; it never ends an
    /// agent. Anything that treats this as the agent's key reintroduces the
    /// three failures documented at the head of this file.
    public var tileId: UUID?
    /// A helper pin lasts only as long as its popped-out tile.
    public var pinned: Bool = false
    /// Orders cap eviction by when the helper was popped out, not last activity.
    public var helperTileOpenedAt: Date?
    /// The last provider-reported context-window telemetry, persisted so a
    /// resumed session seeds its meter with the real prior occupancy (rendered
    /// stale) instead of "unknown". Host-bound like everything else here; the
    /// sync boundary never sees an `AgentRecord`.
    public var lastContextWindow: AgentContextWindowSnapshot?
    /// Monotonic provider-context generation. Compaction success advances it,
    /// and every meter reading is stamped with the generation it describes.
    /// Late readings from a retired runner are rejected by the runner
    /// generation, not by this (T1: stamping each operation's START epoch also
    /// dropped that operation's own post-compaction readings).
    public var contextEpoch: UInt64
    /// Durable write-ahead marker for a manual compaction removed from the FIFO.
    /// Focus text deliberately remains only in the local queue item.
    public var inFlightCompaction: AgentCompactionJournal?
    /// The codex thread id captured from the first turn's `thread.started`,
    /// persisted so a later turn resumes the SAME thread (`codex exec resume
    /// <id>`). Codex mints this id itself and gives no flag to set it, so unlike
    /// claude — whose session UUID is derived from the agent id and never stored
    /// — codex continuity must be STORED. Host-bound like everything here; the
    /// sync boundary never sees an `AgentRecord`.
    ///
    /// Plan: .plans/02-codex-backend-and-toggle.md §3.4. `currentSchemaVersion`
    /// deliberately does NOT move for this: it is an OPTIONAL field both older
    /// and newer builds decode as absent — the same `decodeIfPresent` convention
    /// `snoozedAt`, `sourceItemId`, and `lastContextWindow` already set. Nothing
    /// has to branch on it, so the version marker (which is for a change a reader
    /// MUST branch on) stays put.
    public var codexThreadId: String?

    /// B7.1 — the session id claude itself reported (`system/init`'s
    /// `session_id`), when it differs from Array's own guess. `sessionId(for:)`/
    /// `claudeSessionId(for:)` on `AgentSupervisor` derive a seed from the agent
    /// id and that seed is what a fresh agent still uses (nothing here to
    /// adopt yet); this field is what a later turn resumes once claude has
    /// minted an id Array could not predict — `--fork-session` (B7.2) is the
    /// case that forces this, but any resumed session's own echoed id adopts
    /// here just as validly. `nil` ⇒ still on the derived seed. Provider-
    /// neutral name/shape (mirrors `codexThreadId`) since a future harness
    /// could need the same adoption. Host-bound like everything here; the
    /// sync boundary never sees an `AgentRecord`.
    public var providerSessionId: String?
    /// The concrete model the provider resolved this agent's alias to, as the
    /// harness itself reported it (claude's `system/init` `model`). Persisted so
    /// the context meter has a denominator immediately after a relaunch or a
    /// workspace switch, before the next turn re-observes it.
    public var resolvedModelId: String?
    /// Context windows the provider itself STATED, by the model they belong to
    /// (`resolvedModelId`, else `model`): claude's `result.modelUsage[…]
    /// .contextWindow`, codex's `modelContextWindow`. Persisted so the next
    /// turn's first request — and a relaunch — reads as a percentage before the
    /// provider states it again. Beats pi's models-store, which lacks models it
    /// has never synced (`claude-opus-5-5`).
    public var providerContextWindows: [String: Int] = [:]

    /// B7.2 — set by `/clear` for a claude-backed agent: the session id to
    /// resume-and-fork FROM on the agent's next launch (`claude --resume
    /// <this> --fork-session`), rather than the normal resume/start choice.
    /// `/clear` spends no turn (same as every other Array-owned command), so
    /// this defers the actual rotation to whenever the conversation next
    /// continues; `AgentSupervisor.ingestRuntimeObservation` clears it back
    /// to `nil` the moment the forked id is captured and adopted into
    /// `providerSessionId`. `nil` ⇒ no rotation pending.
    public var pendingSessionForkFrom: String?
    /// `.plans/79` phase 2: this agent's tile shows a session another app
    /// holds — watching it, or waiting to continue it here. While set, no
    /// runner of Array's starts for the agent and the session is not Array's:
    /// the sidebar keeps its row as the other app's. Cleared when the session
    /// becomes this agent's own (`providerSessionId` / `codexThreadId`), or
    /// when the tile turns into a copy.
    public var externalSession: AgentExternalSessionLink?

    // Ticket: docs/38-tickets/90-agent-ux/P4.1-lifecycle-state.md
    //
    // The four STORED lifecycle facts. Nothing here is derived — the four-case
    // `InboxLifecycle` a row is drawn from is P4.2's pure function over these,
    // and computing it here would put the precedence rules (a blocker outranks
    // an explicit settle) in the storage type where two callers would drift.
    //
    // DESKTOP STATE. It may cross to the phone later, but it is NOT in the sync
    // payload today and must not be added to one here (packet's watch-out).
    /// What the human said: `.settled`, an explicit keep-active `.active` pin,
    /// or `.neutral` (the default) to let the auto rules decide.
    public var settledOverride: SettledOverride
    /// When it was settled — by hand or by the auto-settle sweep. Kept beside
    /// the override rather than inside it because history is ordered by when
    /// work ended, and an override that was later cleared still happened.
    public var settledAt: Date?
    /// When a snooze expires. In the FUTURE while the snooze holds.
    public var snoozedUntil: Date?
    // Ticket: docs/38-tickets/90-agent-ux/P4.6-snooze-raised-hand.md
    /// When the snooze was SET. **Schema addition**, written beside
    /// `snoozedUntil` and optional like every lifecycle date, so a record from
    /// before this ticket decodes with it absent.
    ///
    /// It exists because "wake this row early if something needs me" is only
    /// answerable against a reference point: a failure that was already on the
    /// screen when the human snoozed is precisely what they said "not now" to,
    /// and a failure that arrived afterwards is not. Without this date the two
    /// are the same fact and the snooze either hides new trouble or never
    /// holds at all. `snoozedUntil` cannot stand in — it is in the future.
    ///
    /// `currentSchemaVersion` deliberately does NOT move for this (cross-review,
    /// codex): adding an OPTIONAL field that both older and newer builds decode
    /// as absent is not a shape change — it is what `decodeIfPresent` is for, and
    /// it is the convention P4.1's three lifecycle dates and P2D.6's
    /// `sourceItemId` already set. The version marker is for a change a reader
    /// must branch on; nothing has to branch on this one.
    public var snoozedAt: Date?
    /// When it left the list. **`archived` ≠ `settled`**: settled stays in the
    /// list, slim and readable; archived is gone from it.
    public var archivedAt: Date?
    /// When the human closed this agent's tile — the INTENT, written at once and
    /// whatever the agent is doing (confidence pass, sidebar stream).
    ///
    /// `archivedAt` cannot carry it: closing the tile of a working agent must not
    /// bury the turn in History (P2A.5: the work continues), so `close` refuses a
    /// busy agent — and before this field nothing remembered that the tile had been
    /// closed, so the row sat in Active as "ready" for the three days auto-settle
    /// takes. With the intent stored, `lifecycle` derives the rest: blocked, the row
    /// says "Finishing"; the moment nothing blocks it, it is History. No completion
    /// hook writes anything. Optional, decode-if-present, no schema bump — the
    /// `snoozedAt` convention.
    public var closeRequestedAt: Date?
    /// `.plans/102` P2a: the latest report this agent filed about its own work
    /// (`array_report`) and the latest status it DECLARED (`array_status`). The
    /// agent writes these about itself; nothing reads the status into any
    /// observed state. On the record so a relaunch keeps them, and gone with it.
    /// Optional and tolerant, no schema bump (the `snoozedAt` convention): an
    /// older record reads them as absent, and a malformed one is dropped
    /// without dropping the agent.
    public var lastReport: AgentFiledReport? = nil
    public var declaredStatus: AgentDeclaredStatus? = nil
    /// Host-only disclosure preference; absent in older records means expanded.
    public var managedBriefedSessions: Set<String> = []
    public var leadPlanCollapsed: Bool = false
    /// Host observation, transient: never encoded, never conflated with the
    /// agent's declared status. A relaunched watchdog starts a fresh interval.
    public var helperWatchdogNeedsYou: String? = nil

    /// The only timestamps that keep a neutral row out of auto-settle. A prompt
    /// or a turn start is real work; `lastActivityAt` is deliberately absent.
    public var realActivityAt: Date? {
        [latestPromptAt, latestTurnAt].compactMap { $0 }.max()
    }

    /// The latest signal that can raise a row after a snooze. Completion and
    /// failure are separate writers because either one is meaningful to a human.
    public var wakeSignalAt: Date? {
        [failedAt, runCompletedAt].compactMap { $0 }.max()
    }

    /// A completion later than the read watermark is unread. Never visiting is
    /// intentionally treated as read so a relaunch does not light up history.
    public var isUnread: Bool {
        if let latestTerminalEvent {
            return latestTerminalEvent.sequence > acknowledgedTerminalSequence
        }
        guard let runCompletedAt else { return false }
        return runCompletedAt > (lastVisitedAt ?? .distantFuture)
    }

    /// A failure/completion signal that arrived after this snooze and after the
    /// read watermark is woke. Without a snooze there is no raised-hand axis, so a
    /// normal completion remains an unread mark instead of changing vocabulary.
    /// The opposite distant-past default makes a never-visited raised hand visible.
    public var isWoke: Bool {
        guard let snoozedAt, let wakeSignalAt else { return false }
        return wakeSignalAt > snoozedAt
            && wakeSignalAt > (lastVisitedAt ?? .distantPast)
    }

    /// Derive the read-state axis from durable facts plus an optional live pending
    /// request. The request only raises a hand while a snooze is still holding;
    /// the lifecycle blocker itself handles an unsnoozed request.
    public func attention(now: Date, pending: Bool = false) -> InboxAttention {
        let pendingRaised = pending && (snoozedUntil.map { $0 > now } ?? false)
        return InboxAttention.resolve(unread: isUnread, raisedHand: isWoke || pendingRaised)
    }

    /// Derive lifecycle from persisted facts and current observations. No result
    /// is stored on `AgentRecord`; every reader gets a fresh answer.
    public func lifecycle(
        facts: AgentLifecycleFacts = AgentLifecycleFacts(),
        autoSettleAfter: TimeInterval? = nil,
        now: Date
    ) -> InboxLifecycle {
        let snoozeHonoured = InboxLifecycle.snoozeHonoured(
            record: SnoozedAgentFacts(
                snoozedUntil: snoozedUntil,
                snoozedAt: snoozedAt,
                pending: facts.attentionIsYours ? .input : nil,
                failedAt: failedAt,
                runCompletedAt: runCompletedAt),
            now: now)
        var blockers = facts.lifecycleBlockers(now: now)
        // Snooze is a visibility overlay, not a pause or a settle guard: a live
        // runner may be hidden until its derived wake. Human blockers and an
        // unadopted prompt remain visible, and therefore retain their blocker
        // bits. InboxLifecycle.resolve itself stays untouched; P6.3 changes only
        // the input facts supplied to its proven precedence ladder.
        if snoozeHonoured != nil,
           !facts.attentionIsYours,
           !facts.hasUnadoptedPrompt(now: now) {
            blockers.remove(.sessionRunning)
        }
        // A hand-up snooze withholds the shelf date; the stored dates remain
        // untouched. A derived wake is active work for placement purposes, but
        // does not rewrite the real-activity stamps or the metadata timestamp.
        // Without this promotion an old running turn could immediately fall
        // through the inactivity rung and put a newly raised hand back in the
        // settled tail.
        let wakeActivity: Date? = {
            guard let snoozedUntil, snoozedUntil > now,
                  let snoozedAt,
                  let wakeSignalAt,
                  wakeSignalAt > snoozedAt else { return nil }
            return wakeSignalAt
        }()
        let effectiveRealActivityAt = [realActivityAt, wakeActivity].compactMap { $0 }.max()
        let explicitSettledDate = settledAt
            ?? (settledOverride == .settled ? lastActivityAt : nil)
        // `resolve` owns a proven `>=` boundary. Advancing the supplied window by
        // one representable step gives this adapter the packet's strict `>` rule
        // without reopening that shared precedence function.
        let strictWindow = autoSettleAfter.map(\.nextUp)
        // The close intent is rung 0 too, but only once nothing blocks it: a
        // blocked agent whose tile was closed keeps its normal active row, and
        // leaves for History by itself when its turn ends.
        let closedAt = archivedAt ?? (facts.blocksSettlement(now: now) ? nil : closeIntentAt(facts: facts))
        return InboxLifecycle.resolve(
            override: settledOverride,
            blockers: blockers,
            settledAt: explicitSettledDate,
            snoozedUntil: snoozeHonoured,
            archivedAt: closedAt,
            lastActivityAt: effectiveRealActivityAt,
            autoSettleAfter: strictWindow,
            now: now
        )
    }

    /// When this agent was asked to leave the live list: the stored close intent,
    /// or — for a record bound to a tile no workspace document holds — the moment
    /// it last did anything. A binding nothing can find is a closed window
    /// whichever path lost the tile (`.plans/05`, measured: eight records on the
    /// owner's store named tiles the canvas had lost), and it is derived here at
    /// every rebuild rather than repaired lazily on click.
    public func closeIntentAt(facts: AgentLifecycleFacts) -> Date? {
        if let closeRequestedAt { return closeRequestedAt }
        guard facts.tileUnreachable, tileId != nil else { return nil }
        return lastActivityAt
    }

    /// The tile was closed (or lost) while something still blocks the agent.
    /// Its normal row stays live until the turn ends. nil for every agent that
    /// is not closing, and for one already archived. This is not an agent status.
    public func closingSince(facts: AgentLifecycleFacts, now: Date) -> Date? {
        guard archivedAt == nil, facts.blocksSettlement(now: now) else { return nil }
        return closeIntentAt(facts: facts)
    }

    /// Snooze is a visibility action. A live runner is allowed; only a pending
    /// human request or the unadopted-prompt grace window refuses it.
    public func canSnooze(
        facts: AgentLifecycleFacts = AgentLifecycleFacts(),
        now: Date
    ) -> Bool {
        archivedAt == nil
            && !facts.attentionIsYours
            && !facts.descendantBlockers.contains(.pendingInput)
            && !facts.hasUnadoptedPrompt(now: now)
    }

    /// The settle action uses the exact same blocker predicate and shared
    /// lifecycle/action decision as the classifier. The builder folds the
    /// descendant hold into `facts` before calling this; the view's rollup is a
    /// structural witness for the same row-level action predicate.
    public func canSettle(
        facts: AgentLifecycleFacts = AgentLifecycleFacts(),
        autoSettleAfter: TimeInterval? = nil,
        now: Date
    ) -> Bool {
        let blocked = facts.blocksSettlement(now: now)
        return InboxSettlement.canSettle(
            lifecycle: lifecycle(facts: facts, autoSettleAfter: autoSettleAfter, now: now),
            blocked: blocked
        )
    }

    /// Resolve the display title for a derived spawn. This is the only precedence
    /// ladder: explicit name, first prompt, source item, then parent-relative
    /// ordinal. Identifier-shaped automatic candidates are skipped rather than
    /// promoted into the subject line; model, role, and UUID remain metadata.
    /// The identity of a child Array OBSERVES rather than runs.
    ///
    /// C7: a claude `Agent` subagent has no process of Array's and no id of its
    /// own, so its `AgentID` is DERIVED from the parent and the `tool_use` id that
    /// announced it. That has to be deterministic, because the same child is
    /// announced again on every restore and re-observation — a random id would
    /// mint a duplicate agent each time, which is exactly the duplicate-per-tile
    /// failure the shared `.array/` directory already taught this project once.
    ///
    /// SHA-256 over a domain-separated string, truncated to 16 bytes and stamped
    /// as a v4-shaped UUID so nothing downstream has to learn a second id format.
    /// The domain tag keeps this from colliding with any other derived id.
    public static func observedChildID(parentAgentID: UUID, toolUseID: String) -> UUID {
        let seed = "array.observed-child.v1|\(parentAgentID.uuidString)|\(toolUseID)"
        var digest = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
        digest[6] = (digest[6] & 0x0F) | 0x40
        digest[8] = (digest[8] & 0x3F) | 0x80
        return UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        ))
    }

    public static func resolveDerivedDisplayName(
        explicitName: String? = nil,
        firstPrompt: String? = nil,
        sourceItemId: String? = nil,
        parentName: String? = nil,
        parentRelativeOrdinal: Int? = nil,
        model: String? = nil,
        role: String? = nil,
        id: UUID? = nil
    ) -> AgentDisplayNameProposal? {
        if let explicitName,
           let name = AgentName.fromExplicitName(explicitName),
           !AgentName.isIdentifier(name, model: model, role: role, id: id) {
            return AgentDisplayNameProposal(name: name, source: .manual)
        }
        if let firstPrompt,
           let name = AgentName.fromPrompt(firstPrompt),
           !AgentName.isIdentifier(name, model: model, role: role, id: id) {
            return AgentDisplayNameProposal(name: name, source: .prompt)
        }
        if let sourceItemId,
           let name = AgentName.fromSourceItem(sourceItemId),
           !AgentName.isIdentifier(name, model: model, role: role, id: id) {
            return AgentDisplayNameProposal(name: name, source: .sourceItem)
        }
        if let parentRelativeOrdinal,
           let name = AgentName.fromParent(parentName, ordinal: parentRelativeOrdinal) {
            return AgentDisplayNameProposal(name: name, source: .parent)
        }
        return nil
    }

    public init(
        schemaVersion: Int = AgentRecord.currentSchemaVersion,
        id: AgentID,
        displayName: String,
        displayNameSource: AgentDisplayNameSource = .manual,
        namingRequest: NamingRequest? = nil,
        role: String? = nil,
        harness: AgentHarness? = nil,
        mode: AgentMode = .free,
        model: String,
        thinking: String,
        cwd: String,
        projectRoot: String? = nil,
        checkoutRoot: String? = nil,
        homeRelativePath: String? = nil,
        lastObservedWhere: String? = nil,
        worktreeId: String? = nil,
        worktreeBranch: String? = nil,
        projectId: UUID? = nil,
        parentAgentID: AgentID? = nil,
        capabilities: AgentCapabilities = .managed,
        sourceItemId: String? = nil,
        parentRelativeOrdinal: Int? = nil,
        nextChildOrdinal: Int = 1,
        createdAt: Date,
        lastActivityAt: Date,
        latestPromptAt: Date? = nil,
        latestTurnAt: Date? = nil,
        failedAt: Date? = nil,
        runCompletedAt: Date? = nil,
        latestTerminalEvent: AgentTerminalEvent? = nil,
        acknowledgedTerminalSequence: UInt64 = 0,
        lastVisitedAt: Date? = nil,
        tileId: UUID? = nil,
        lastContextWindow: AgentContextWindowSnapshot? = nil,
        contextEpoch: UInt64 = 0,
        inFlightCompaction: AgentCompactionJournal? = nil,
        codexThreadId: String? = nil,
        providerSessionId: String? = nil,
        resolvedModelId: String? = nil,
        pendingSessionForkFrom: String? = nil,
        externalSession: AgentExternalSessionLink? = nil,
        settledOverride: SettledOverride = .default,
        settledAt: Date? = nil,
        snoozedUntil: Date? = nil,
        snoozedAt: Date? = nil,
        archivedAt: Date? = nil,
        closeRequestedAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.displayName = displayName
        self.displayNameSource = displayNameSource
        self.namingRequest = namingRequest
        self.role = role
        self.harness = harness
        self.mode = mode
        self.model = model
        self.thinking = thinking
        self.cwd = cwd
        self.projectRoot = projectRoot
        self.checkoutRoot = checkoutRoot ?? cwd
        self.homeRelativePath = homeRelativePath
        self.lastObservedWhere = lastObservedWhere ?? cwd
        self.worktreeId = worktreeId
        self.worktreeBranch = worktreeBranch
        self.projectId = projectId
        self.parentAgentID = parentAgentID
        self.capabilities = capabilities
        self.sourceItemId = sourceItemId
        self.parentRelativeOrdinal = parentRelativeOrdinal
        self.nextChildOrdinal = max(1, nextChildOrdinal)
        self.createdAt = createdAt
        self.lastActivityAt = lastActivityAt
        self.latestPromptAt = latestPromptAt
        self.latestTurnAt = latestTurnAt
        self.failedAt = failedAt
        self.runCompletedAt = runCompletedAt
        self.latestTerminalEvent = latestTerminalEvent
        self.acknowledgedTerminalSequence = acknowledgedTerminalSequence
        self.lastVisitedAt = lastVisitedAt
        self.tileId = tileId
        self.lastContextWindow = lastContextWindow
        self.contextEpoch = contextEpoch
        self.inFlightCompaction = inFlightCompaction
        self.codexThreadId = codexThreadId
        self.providerSessionId = providerSessionId
        self.resolvedModelId = resolvedModelId
        self.pendingSessionForkFrom = pendingSessionForkFrom
        self.externalSession = externalSession
        self.settledOverride = settledOverride
        self.settledAt = settledAt
        self.snoozedUntil = snoozedUntil
        self.snoozedAt = snoozedAt
        self.archivedAt = archivedAt
        self.closeRequestedAt = closeRequestedAt
    }

    /// Defensive read for legacy records that used a model id, role id, UUID, or
    /// blank value as the title. The raw value remains available for migration
    /// diagnostics, but every presentation path has a safe human projection.
    public var displayNameIsIdentifier: Bool {
        AgentName.isIdentifier(displayName, model: model, role: role, id: id.rawValue)
    }

    /// The local, human-facing title. Prompt provenance is intentionally retained
    /// here for the desktop row; `syncDisplayName` is the boundary-safe twin.
    public var humanDisplayName: String {
        guard let label = AgentName.displayLabel(displayName),
              displayNameSource == .manual || !displayNameIsIdentifier else {
            return Self.defaultAgentName
        }
        return label
    }

    /// The full stored title, uncut. Only a namer that needs the user's original
    /// words as SOURCE MATERIAL should read this — never a painting surface,
    /// which must take `humanDisplayName` so one display cap governs every
    /// surface.
    public var storedDisplayName: String {
        AgentName.normalizedLabel(displayName) ?? Self.defaultAgentName
    }

    /// The only name projection allowed into an activity/sync snapshot. Prompt,
    /// source-item, and parent-derived names are useful locally but remain
    /// automatic/tainted text at the boundary; the payload gets the sentinel.
    public var syncDisplayName: String {
        switch displayNameSource {
        case .prompt, .sourceItem, .parent, .sentinel:
            // `.sentinel` means the provenance is not permissioned for a human
            // title. Keep even a malformed sentinel record redacted at the
            // boundary; a decoded unknown source is normalized to this case.
            return Self.defaultAgentName
        case .harness, .generated, .agent, .requested:
            // OPEN DECISION, deliberately fail-closed for now. An agent-set
            // name (`.agent`, `.requested`) is model-authored text too, so it
            // takes the same side.
            //
            // Both of these ARE model-authored summaries rather than slices of
            // the user's own text, which is the distinction I5 actually cares
            // about — so there is a real argument that they may cross where a
            // truncated prompt may not. Publishing them is a one-line move to
            // the `.manual` arm below. It is not made here because widening the
            // boundary is a privacy decision, not a naming one, and the cost of
            // being wrong is asymmetric: a redundant "New agent" on the phone is
            // an annoyance, a leaked summary is not retractable.
            return Self.defaultAgentName
        case .manual:
            return humanDisplayName
        }
    }

    /// Normalize one record read from disk and report whether its bytes should be
    /// rewritten. Identifier-shaped and blank legacy names become the sentinel;
    /// ordinary names receive the same cap/whitespace policy as new names.
    @discardableResult
    public mutating func migrateDisplayNameIfNeeded() -> Bool {
        let normalized = AgentName.normalizedLabel(displayName)
        // A source marked `.manual` is provenance-confirmed, not a legacy guess.
        // Identifier-shaped text is migrated only when it still carries an
        // automatic source; an exact human choice such as `operator`, the model
        // id/suffix, or a UUID is left intact.
        let invalid = normalized == nil
            || (displayNameIsIdentifier && displayNameSource != .manual)
        let desiredName = invalid ? Self.defaultAgentName : (normalized ?? Self.defaultAgentName)
        let desiredSource = invalid ? AgentDisplayNameSource.sentinel : displayNameSource
        guard displayName != desiredName || displayNameSource != desiredSource else { return false }
        displayName = desiredName
        displayNameSource = desiredSource
        return true
    }

    /// Adopt an automatic title that did not come through the CAS — a provider's
    /// own conversation title, read from its session store.
    ///
    /// The authority ladder is the entire guard. `.manual` is never replaced;
    /// nor is a source that outranks the incoming one, so an explicit Generate
    /// Name is not undone by the next harness poll. Equal authority DOES replace,
    /// because a harness title tracks a conversation that is still moving.
    ///
    /// Returns whether the record changed. Re-reading the same title is a no-op
    /// rather than a write — this runs on every turn completion, and a record
    /// that persists on each one would rewrite the store for nothing.
    @discardableResult
    public mutating func adoptAutomaticName(
        _ rawName: String,
        source: AgentDisplayNameSource
    ) -> Bool {
        guard !source.isManual, !displayNameSource.isManual else { return false }
        guard source.authority >= displayNameSource.authority else { return false }
        guard let normalized = AgentName.normalizedLabel(rawName),
              !AgentName.isIdentifier(normalized, model: model, role: role, id: id.rawValue) else {
            return false
        }
        guard displayName != normalized || displayNameSource != source else { return false }
        displayName = normalized
        displayNameSource = source
        // Any proposal in flight is now dead: its `expectedName` was the title
        // this call just replaced, so its CAS can never succeed again. Clearing
        // the marker is bookkeeping, not policy — leaving it armed strands the
        // record with a request no completion can ever consume.
        namingRequest = nil
        return true
    }

    /// Whether an automatic namer should bother running at all. False once a
    /// person has named the agent, and once a namer of equal or greater
    /// authority has already produced a title.
    public func acceptsAutomaticName(from source: AgentDisplayNameSource) -> Bool {
        guard !source.isManual, !displayNameSource.isManual else { return false }
        return source.authority >= displayNameSource.authority
    }

    /// Arm one automatic name proposal and capture the exact title it is allowed
    /// to replace. A later call supersedes the earlier request by id.
    @discardableResult
    public mutating func beginNamingRequest(id: UUID = UUID()) -> NamingRequest {
        let request = NamingRequest(id: id, expectedName: displayName)
        namingRequest = request
        return request
    }

    /// Complete an automatic proposal only through the request's compare-and-swap.
    /// The marker and the expected title are checked together on the way out; a
    /// check made only before starting the work leaves a human rename vulnerable
    /// to a late completion.
    ///
    /// The landed source is `.generated`, which outranks every other automatic
    /// source. It used to be `.prompt`, and that was wrong in both directions: it
    /// claimed the text came from the user when a model wrote it, and it left an
    /// explicitly requested name no stronger than the truncation it replaced.
    @discardableResult
    public mutating func applyGeneratedName(_ generatedName: String, for request: NamingRequest) -> Bool {
        guard namingRequest?.id == request.id,
              displayName == request.expectedName else { return false }
        guard let normalized = AgentName.normalizedLabel(generatedName),
              !AgentName.isIdentifier(normalized, model: model, role: role, id: id.rawValue) else {
            namingRequest = nil
            return false
        }
        displayName = normalized
        displayNameSource = .generated
        namingRequest = nil
        return true
    }

    // Dates are encoded as `timeIntervalSinceReferenceDate` Doubles, following
    // `AgentActivityEvent`'s precedent and for the same two reasons recorded
    // there: `JSONCodec.makeEncoder` uses `.iso8601` with no fractional-second
    // component, which truncates a real `Date()`; and `timeIntervalSince1970`
    // is itself lossy on round-trip (it adds then re-subtracts 978307200, and
    // that does not always invert exactly in floating point).
    // `timeIntervalSinceReferenceDate` IS Date's storage, so no arithmetic
    // conversion happens and the round-trip is exact.
    enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion, id, displayName, displayNameSource, namingRequest, role, harness, mode, model, thinking, cwd
        case projectRoot, checkoutRoot, homeRelativePath, lastObservedWhere, worktreeId
        case worktreeBranch, projectId, parentAgentID, supersededBy, capabilities, sourceItemId
        case delegationContext, helperNaming, spawnResultHandle, workspaceToolsEnabled, identityColor, characterName, automaticCharacterIndex, pendingTitleNotice
        case parentRelativeOrdinal, nextChildOrdinal
        case createdAtReferenceInterval, lastActivityAtReferenceInterval
        case latestPromptAtReferenceInterval, latestTurnAtReferenceInterval
        case failedAtReferenceInterval, runCompletedAtReferenceInterval
        case latestTerminalEvent, acknowledgedTerminalSequence
        case lastVisitedAtReferenceInterval
        case tileId, pinned, helperTileOpenedAtReferenceInterval
        case lastContextWindow
        case contextEpoch
        case inFlightCompaction
        case codexThreadId
        case providerSessionId
        case resolvedModelId
        case providerContextWindows
        case pendingSessionForkFrom
        case externalSession
        // P4.1. The three lifecycle dates take reference intervals for exactly
        // the reason above — a settled-at that drifts on reload reorders
        // history.
        case settledOverride
        case settledAtReferenceInterval, snoozedUntilReferenceInterval, archivedAtReferenceInterval
        // P4.6. A fourth lifecycle date, encoded the same way for the same
        // reason: the newness test compares against it, so drift on reload
        // would move the line between "I already saw that" and "this is new".
        case snoozedAtReferenceInterval
        // Confidence pass: the close intent, encoded like every lifecycle date.
        case closeRequestedAtReferenceInterval
        // `.plans/102` P2a: self-filed report and declared status.
        case lastReport, declaredStatus, leadPlanCollapsed, managedBriefedSessions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        id = try container.decode(AgentID.self, forKey: .id)
        displayName = try container.decode(String.self, forKey: .displayName)
        role = try container.decodeIfPresent(String.self, forKey: .role)
        harness = try container.decodeIfPresent(AgentHarness.self, forKey: .harness)
        mode = (try? container.decodeIfPresent(AgentMode.self, forKey: .mode)) ?? .free
        model = try container.decode(String.self, forKey: .model)
        // A pre-provenance record has no source field. Identifier-shaped and
        // blank legacy seeds were automatic, while every other old title is
        // treated as a human name. A record that carries `.manual` is explicit
        // provenance and must win even when its text happens to equal metadata.
        // A PRESENT but unknown source is different: its text has no trusted
        // provenance, so both the source and the rendered value fail closed.
        if let rawSource = try container.decodeIfPresent(String.self, forKey: .displayNameSource) {
            if let decodedSource = AgentDisplayNameSource(rawValue: rawSource) {
                displayNameSource = decodedSource
            } else {
                displayName = Self.defaultAgentName
                displayNameSource = .sentinel
            }
        } else {
            displayNameSource = AgentName.normalizedLabel(displayName) == nil
                || AgentName.isIdentifier(displayName, model: model, role: role, id: id.rawValue)
                ? .sentinel
                : .manual
        }
        namingRequest = try container.decodeIfPresent(NamingRequest.self, forKey: .namingRequest)
        thinking = try container.decode(String.self, forKey: .thinking)
        cwd = try container.decode(String.self, forKey: .cwd)
        projectRoot = try container.decodeIfPresent(String.self, forKey: .projectRoot)
        checkoutRoot = try container.decodeIfPresent(String.self, forKey: .checkoutRoot) ?? cwd
        homeRelativePath = try container.decodeIfPresent(String.self, forKey: .homeRelativePath)
        lastObservedWhere = try container.decodeIfPresent(String.self, forKey: .lastObservedWhere) ?? cwd
        worktreeId = try container.decodeIfPresent(String.self, forKey: .worktreeId)
        worktreeBranch = try container.decodeIfPresent(String.self, forKey: .worktreeBranch)
        projectId = try container.decodeIfPresent(UUID.self, forKey: .projectId)
        parentAgentID = try container.decodeIfPresent(AgentID.self, forKey: .parentAgentID)
        capabilities = (try? container.decodeIfPresent(
            AgentCapabilities.self, forKey: .capabilities)) ?? .managed
        sourceItemId = try container.decodeIfPresent(String.self, forKey: .sourceItemId)
        delegationContext = try? container.decodeIfPresent(AgentDelegationContext.self, forKey: .delegationContext)
        helperNaming = try? container.decodeIfPresent(AgentHelperNamingContext.self, forKey: .helperNaming)
        spawnResultHandle = (try? container.decodeIfPresent(String.self, forKey: .spawnResultHandle)) ?? nil
        workspaceToolsEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .workspaceToolsEnabled)) ?? false
        identityColor = (try? container.decodeIfPresent(String.self, forKey: .identityColor)) ?? nil
        automaticCharacterIndex = (try? container.decodeIfPresent(Int.self, forKey: .automaticCharacterIndex)) ?? nil
        if let index = automaticCharacterIndex, index < 0 { automaticCharacterIndex = nil }
        characterName = (try? container.decodeIfPresent(String.self, forKey: .characterName)) ?? nil
        pendingTitleNotice = (try? container.decodeIfPresent(AgentTitleNotice.self, forKey: .pendingTitleNotice)) ?? nil
        parentRelativeOrdinal = try container.decodeIfPresent(Int.self, forKey: .parentRelativeOrdinal)
        supersededBy = try container.decodeIfPresent(AgentID.self, forKey: .supersededBy)
        nextChildOrdinal = max(1, try container.decodeIfPresent(Int.self, forKey: .nextChildOrdinal) ?? 1)
        createdAt = Date(timeIntervalSinceReferenceDate:
            try container.decode(Double.self, forKey: .createdAtReferenceInterval))
        lastActivityAt = Date(timeIntervalSinceReferenceDate:
            try container.decode(Double.self, forKey: .lastActivityAtReferenceInterval))
        // New lifecycle/attention dates are tolerant by design. A malformed
        // optional timestamp is treated as absent so one bad field cannot drop
        // the whole host-bound agent record during restore.
        let latestPromptInterval = (try? container.decodeIfPresent(
            Double.self, forKey: .latestPromptAtReferenceInterval)) ?? nil
        let latestTurnInterval = (try? container.decodeIfPresent(
            Double.self, forKey: .latestTurnAtReferenceInterval)) ?? nil
        let failedInterval = (try? container.decodeIfPresent(
            Double.self, forKey: .failedAtReferenceInterval)) ?? nil
        let completedInterval = (try? container.decodeIfPresent(
            Double.self, forKey: .runCompletedAtReferenceInterval)) ?? nil
        let visitedInterval = (try? container.decodeIfPresent(
            Double.self, forKey: .lastVisitedAtReferenceInterval)) ?? nil
        latestPromptAt = latestPromptInterval.map(Date.init(timeIntervalSinceReferenceDate:))
        latestTurnAt = latestTurnInterval.map(Date.init(timeIntervalSinceReferenceDate:))
        failedAt = failedInterval.map(Date.init(timeIntervalSinceReferenceDate:))
        runCompletedAt = completedInterval.map(Date.init(timeIntervalSinceReferenceDate:))
        latestTerminalEvent = try? container.decodeIfPresent(
            AgentTerminalEvent.self, forKey: .latestTerminalEvent)
        acknowledgedTerminalSequence = (try? container.decodeIfPresent(
            UInt64.self, forKey: .acknowledgedTerminalSequence)) ?? 0
        // A pre-0.5.2 completion has no honest outcome. Leave the event absent;
        // `isUnread` keeps using its timestamp watermark until a real sequenced
        // terminal event arrives.
        lastVisitedAt = visitedInterval.map(Date.init(timeIntervalSinceReferenceDate:))
        tileId = try container.decodeIfPresent(UUID.self, forKey: .tileId)
        pinned = tileId != nil && ((try? container.decodeIfPresent(Bool.self, forKey: .pinned)) ?? false)
        helperTileOpenedAt = (try? container.decodeIfPresent(Double.self, forKey: .helperTileOpenedAtReferenceInterval))
            .map(Date.init(timeIntervalSinceReferenceDate:))
        // Tolerant like the lifecycle dates above: malformed telemetry reads as
        // absent rather than dropping the whole record.
        lastContextWindow = (try? container.decodeIfPresent(
            AgentContextWindowSnapshot.self, forKey: .lastContextWindow)) ?? nil
        contextEpoch = (try? container.decodeIfPresent(UInt64.self, forKey: .contextEpoch)) ?? 0
        inFlightCompaction = try? container.decodeIfPresent(
            AgentCompactionJournal.self, forKey: .inFlightCompaction)
        // Optional, tolerant, no schema bump — the snoozedAt/sourceItemId
        // precedent. A record from before this plan decodes it as absent.
        codexThreadId = try container.decodeIfPresent(String.self, forKey: .codexThreadId)
        // B7.1. Same optional, tolerant, no-schema-bump convention: a record
        // from before this ticket decodes it as absent (still on the derived
        // seed).
        providerSessionId = try container.decodeIfPresent(String.self, forKey: .providerSessionId)
        resolvedModelId = try container.decodeIfPresent(String.self, forKey: .resolvedModelId)
        providerContextWindows = (try? container.decodeIfPresent(
            [String: Int].self, forKey: .providerContextWindows)) ?? [:]
        pendingSessionForkFrom = try container.decodeIfPresent(String.self, forKey: .pendingSessionForkFrom)
        // A link this build cannot read is dropped, never fatal: the record is
        // still an agent, and the session is still the other app's.
        externalSession = try? container.decodeIfPresent(AgentExternalSessionLink.self, forKey: .externalSession)
        // P4.1. Decoded through `SettledOverride(persistedRawValue:)` rather
        // than as the enum directly: a record written by a newer build with a
        // case this one has never heard of must read as `.neutral`, not throw
        // and lose the agent. A record written BEFORE this ticket has no key at
        // all and takes the same path.
        settledOverride = SettledOverride(
            persistedRawValue: try container.decodeIfPresent(String.self, forKey: .settledOverride))
        settledAt = try container.decodeIfPresent(Double.self, forKey: .settledAtReferenceInterval)
            .map(Date.init(timeIntervalSinceReferenceDate:))
        snoozedUntil = try container.decodeIfPresent(Double.self, forKey: .snoozedUntilReferenceInterval)
            .map(Date.init(timeIntervalSinceReferenceDate:))
        snoozedAt = try container.decodeIfPresent(Double.self, forKey: .snoozedAtReferenceInterval)
            .map(Date.init(timeIntervalSinceReferenceDate:))
        archivedAt = try container.decodeIfPresent(Double.self, forKey: .archivedAtReferenceInterval)
            .map(Date.init(timeIntervalSinceReferenceDate:))
        // Tolerant: a malformed close stamp reads as absent rather than dropping
        // the record — losing a close is recoverable, losing the agent is not.
        closeRequestedAt = ((try? container.decodeIfPresent(
            Double.self, forKey: .closeRequestedAtReferenceInterval)) ?? nil)
            .map(Date.init(timeIntervalSinceReferenceDate:))
        lastReport = (try? container.decodeIfPresent(AgentFiledReport.self, forKey: .lastReport)) ?? nil
        managedBriefedSessions = (try? container.decodeIfPresent(Set<String>.self, forKey: .managedBriefedSessions)) ?? []
        leadPlanCollapsed = (try? container.decodeIfPresent(Bool.self, forKey: .leadPlanCollapsed)) ?? false
        declaredStatus = ((try? container.decodeIfPresent(
            AgentDeclaredStatus.Stored.self, forKey: .declaredStatus)) ?? nil)?.status
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(id, forKey: .id)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(displayNameSource, forKey: .displayNameSource)
        try container.encodeIfPresent(namingRequest, forKey: .namingRequest)
        try container.encodeIfPresent(role, forKey: .role)
        try container.encodeIfPresent(harness, forKey: .harness)
        try container.encode(mode, forKey: .mode)
        try container.encode(model, forKey: .model)
        try container.encode(thinking, forKey: .thinking)
        try container.encode(cwd, forKey: .cwd)
        try container.encodeIfPresent(projectRoot, forKey: .projectRoot)
        try container.encode(checkoutRoot, forKey: .checkoutRoot)
        try container.encodeIfPresent(homeRelativePath, forKey: .homeRelativePath)
        try container.encode(lastObservedWhere, forKey: .lastObservedWhere)
        try container.encodeIfPresent(worktreeId, forKey: .worktreeId)
        try container.encodeIfPresent(worktreeBranch, forKey: .worktreeBranch)
        try container.encodeIfPresent(projectId, forKey: .projectId)
        try container.encodeIfPresent(parentAgentID, forKey: .parentAgentID)
        if capabilities != .managed {
            try container.encode(capabilities, forKey: .capabilities)
        }
        try container.encodeIfPresent(sourceItemId, forKey: .sourceItemId)
        try container.encodeIfPresent(delegationContext, forKey: .delegationContext)
        try container.encodeIfPresent(helperNaming, forKey: .helperNaming)
        try container.encodeIfPresent(spawnResultHandle, forKey: .spawnResultHandle)
        if workspaceToolsEnabled { try container.encode(true, forKey: .workspaceToolsEnabled) }
        try container.encodeIfPresent(identityColor, forKey: .identityColor)
        try container.encodeIfPresent(automaticCharacterIndex, forKey: .automaticCharacterIndex)
        try container.encodeIfPresent(characterName, forKey: .characterName)
        try container.encodeIfPresent(pendingTitleNotice, forKey: .pendingTitleNotice)
        try container.encodeIfPresent(parentRelativeOrdinal, forKey: .parentRelativeOrdinal)
        try container.encodeIfPresent(supersededBy, forKey: .supersededBy)
        if nextChildOrdinal != 1 {
            try container.encode(nextChildOrdinal, forKey: .nextChildOrdinal)
        }
        try container.encode(createdAt.timeIntervalSinceReferenceDate, forKey: .createdAtReferenceInterval)
        try container.encode(lastActivityAt.timeIntervalSinceReferenceDate, forKey: .lastActivityAtReferenceInterval)
        try container.encodeIfPresent(latestPromptAt?.timeIntervalSinceReferenceDate,
                                      forKey: .latestPromptAtReferenceInterval)
        try container.encodeIfPresent(latestTurnAt?.timeIntervalSinceReferenceDate,
                                      forKey: .latestTurnAtReferenceInterval)
        try container.encodeIfPresent(failedAt?.timeIntervalSinceReferenceDate,
                                      forKey: .failedAtReferenceInterval)
        try container.encodeIfPresent(runCompletedAt?.timeIntervalSinceReferenceDate,
                                      forKey: .runCompletedAtReferenceInterval)
        try container.encodeIfPresent(latestTerminalEvent, forKey: .latestTerminalEvent)
        if acknowledgedTerminalSequence != 0 {
            try container.encode(acknowledgedTerminalSequence, forKey: .acknowledgedTerminalSequence)
        }
        try container.encodeIfPresent(lastVisitedAt?.timeIntervalSinceReferenceDate,
                                      forKey: .lastVisitedAtReferenceInterval)
        try container.encodeIfPresent(tileId, forKey: .tileId)
        if pinned { try container.encode(true, forKey: .pinned) }
        try container.encodeIfPresent(helperTileOpenedAt?.timeIntervalSinceReferenceDate, forKey: .helperTileOpenedAtReferenceInterval)
        try container.encodeIfPresent(lastContextWindow, forKey: .lastContextWindow)
        if contextEpoch != 0 { try container.encode(contextEpoch, forKey: .contextEpoch) }
        try container.encodeIfPresent(inFlightCompaction, forKey: .inFlightCompaction)
        try container.encodeIfPresent(codexThreadId, forKey: .codexThreadId)
        try container.encodeIfPresent(providerSessionId, forKey: .providerSessionId)
        try container.encodeIfPresent(resolvedModelId, forKey: .resolvedModelId)
        if !providerContextWindows.isEmpty {
            try container.encode(providerContextWindows, forKey: .providerContextWindows)
        }
        try container.encodeIfPresent(pendingSessionForkFrom, forKey: .pendingSessionForkFrom)
        try container.encodeIfPresent(externalSession, forKey: .externalSession)
        // P4.1. `.neutral` is written as ABSENCE, the same way a headless
        // record omits `tileId`: the default is "nobody has said anything", and
        // a stored word saying so is noise that also makes every pre-P4.1
        // record differ from a freshly written one for no reason.
        if settledOverride != .default {
            try container.encode(settledOverride, forKey: .settledOverride)
        }
        try container.encodeIfPresent(settledAt?.timeIntervalSinceReferenceDate,
                                      forKey: .settledAtReferenceInterval)
        try container.encodeIfPresent(snoozedUntil?.timeIntervalSinceReferenceDate,
                                      forKey: .snoozedUntilReferenceInterval)
        try container.encodeIfPresent(snoozedAt?.timeIntervalSinceReferenceDate,
                                      forKey: .snoozedAtReferenceInterval)
        try container.encodeIfPresent(archivedAt?.timeIntervalSinceReferenceDate,
                                      forKey: .archivedAtReferenceInterval)
        try container.encodeIfPresent(closeRequestedAt?.timeIntervalSinceReferenceDate,
                                      forKey: .closeRequestedAtReferenceInterval)
        try container.encodeIfPresent(lastReport, forKey: .lastReport)
        try container.encode(managedBriefedSessions, forKey: .managedBriefedSessions)
        try container.encode(leadPlanCollapsed, forKey: .leadPlanCollapsed)
        try container.encodeIfPresent(declaredStatus.map(AgentDeclaredStatus.Stored.init), forKey: .declaredStatus)
    }

    // Lifecycle (settle / snooze) landed above in P4.1 as STORED FACTS ONLY.
    // Nothing runtime-shaped belongs here: a pid, a pane target, or a resume
    // cursor is `ManagedAgentSessionRecord`'s.
}
