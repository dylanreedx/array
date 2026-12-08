import ContinuumRevivedAgentContent
import Foundation

// Queue 91 P2 — private runtime observations and the canonical host-local
// Home / Where / What projector. These types carry filesystem URLs, so they are
// intentionally not Codable and must never replace AgentRuntimeEvent or
// AgentActivityEvent at a sync boundary.

/// Private provider evidence that is richer than the shared runtime stream.
/// A provider adapter may report its explicit cwd and whitelisted tool targets;
/// it may not place raw args, command bodies, prompts, results, or provider
/// routing identifiers in this value.
public enum AgentRuntimeObservation: Equatable, Sendable {
    case workingDirectory(URL, observedAt: Date)
    case toolActivity(itemId: String, activity: AgentObservedActivity)
    /// A provider-minted session/thread id captured from the live stream (codex
    /// mints its own `thread_id` on `thread.started` with no flag to set it).
    /// It rides this host-local side channel rather than an `AgentRuntimeEvent`
    /// because the supervisor rebinds every event's threadId to the agent's own
    /// derived id before delivery — so the captured id could not survive on an
    /// event. The supervisor persists it to `AgentRecord.codexThreadId` to
    /// resume the same thread later. Not a location fact: the projector ignores
    /// it.
    case threadId(String)
    /// B7.1 — the session id claude itself echoed back on `system/init`,
    /// captured so a later turn can adopt it instead of Array's own guess
    /// (`AgentSupervisor.claudeSessionId(for:)`). Same host-local side channel
    /// and same reason as `threadId`, but a DISTINCT case rather than reusing
    /// it: `threadId` already means "persist to `AgentRecord.codexThreadId`"
    /// everywhere it is handled, and this needs its own field
    /// (`AgentRecord.providerSessionId`). Not a location fact: the projector
    /// ignores it.
    case providerSessionId(String)
    /// The CONCRETE model claude resolved an alias to, echoed on `system/init`
    /// (`"model":"claude-opus-5"`). The Claude harness offers three aliases —
    /// `anthropic/opus`, `anthropic/sonnet`, `anthropic/haiku` (retired) — and the context
    /// window catalogue is keyed by concrete ids, so the alias never matched and
    /// claude agents had no denominator: the context ring was empty for every
    /// claude agent, always. It rides this host-local side channel for the same
    /// reason as `providerSessionId` — the supervisor rebinds every event's
    /// threadId, so it could not survive on an `AgentRuntimeEvent`. Persisted to
    /// `AgentRecord.resolvedModelId` so a relaunch or a workspace switch can seed
    /// the meter before the next turn. Not a location fact: the projector
    /// ignores it.
    case resolvedModel(String)
    /// Bounded tool detail for `AgentToolDetailStore`, riding the same
    /// host-local side channel as `threadId` and for the same reason: it must
    /// never enter `AgentRuntimeEvent` (the I5 sync boundary), and the store —
    /// non-Codable, TTL-scoped, fail-closed redactor, hard caps — is the
    /// sanctioned home for argument and output detail
    /// (`plan-managed-agent-tile-polish.md` §12.3).
    ///
    /// `.plans/45` — this is the supply behind the tool rows. The presenter
    /// already knew how to say "Searched for {query}", "Exit code: 1" and
    /// "Duration: 8.2s"; production fed it a bare operation gerund, so every
    /// row rendered as `search` / `searching` / `Completed` and nothing else.
    /// The location projector ignores this case: it is not a location fact.
    case toolDetail(itemId: String, detail: AgentToolDetailObservation)
    /// TR-04 — the slash commands the harness itself says this session has.
    ///
    /// claude publishes `slash_commands` on `system/init` and Array threw it
    /// away, so `AgentSessionCommandCapabilities.advertisedNames` was nil in
    /// every production code path that ever existed. The classifier's "the
    /// harness did not advertise this, refuse it" branch was therefore
    /// unreachable, and every one of the 34 baseline claude commands — including
    /// the ones that only mean anything inside claude's own TUI — was serialized
    /// and sent as an ordinary prompt.
    ///
    /// It rides this host-local side channel for exactly the reason
    /// `providerSessionId` does: the supervisor rebinds every event's threadId
    /// before delivery, so a fact captured mid-stream cannot survive on an
    /// `AgentRuntimeEvent`. It is also not Codable state and must never cross
    /// the I5 sync boundary. Not a location fact: the projector ignores it.
    case advertisedCommands([String])
    /// ST-01 — an ACCOUNT-scoped provider quota reading (claude's
    /// `rate_limit_event`, codex's `account/rateLimits/updated`).
    ///
    /// It rides this host-local side channel for the same reason as
    /// `resolvedModel` and `providerSessionId`: the supervisor rebinds every
    /// `AgentRuntimeEvent`'s threadId before delivery, so a value captured here
    /// could not survive on an event. But it also must not become an event for
    /// a second, stronger reason — an account quota is not thread state at all.
    /// It belongs to the signed-in account, is shared by every agent on that
    /// harness across every project, and putting it on the per-agent event log
    /// (the I5 sync boundary) would both mislabel it and leak account facts into
    /// a per-agent payload.
    ///
    /// The supervisor stores it keyed by HARNESS, never on an `AgentRecord`.
    /// Not a location fact: the projector ignores it.
    case accountQuota(AgentAccountQuotaSnapshot)
    /// S3 — the provider is retrying a failed request (claude `api_retry`,
    /// codex `error` with `willRetry`, pi `auto_retry_start`); nil when it says
    /// the retry is over (pi `auto_retry_end`). Turn presence, not location:
    /// the projector ignores it.
    case providerRetry(AgentTurnPresence.Retry?)
    /// The title the harness gave its own session (agy's ACP
    /// `session_info_update`). A naming source, not a location fact: the
    /// projector ignores it.
    case providerTitle(String)
}

/// The single host-local privacy boundary for strings that can become file
/// disclosure text. It deliberately returns display paths, never filesystem
/// locations: ordinary repository-relative paths survive, while every private
/// or ambiguous syntax is reduced to a non-secret basename (or dropped).
public enum AgentToolDetailDisplaySanitizer {
    private enum ScalarPolicy { case singleLine, diff }
    private struct PolicyViews {
        let authored: String
        let classified: String
        let authoredHostile: Bool
        let classifiedHostile: Bool

        var hasHostileDisclosureShape: Bool { authoredHostile || classifiedHostile }
    }

    // Explicit-secret transformations share the same strict work window as the
    // store's substring fingerprint witness. This prevents an attacker from
    // turning nested encodings into an unbounded candidate cross-product.
    private static let explicitSecretWorkBudget = 1_024
    private static let bidiScalars: Set<UInt32> = [
        0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
        0x2066, 0x2067, 0x2068, 0x2069
    ]

    public static func path(_ raw: String, explicitSecrets: [String] = [], maxBytes: Int = AgentToolDetailObservation.FileChange.maxPathCharacters) -> String? {
        let authored = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let views = policyViews(authored, explicitSecrets: explicitSecrets,
                                      maxInputBytes: max(4_096, maxBytes), scalarPolicy: .singleLine) else { return nil }
        let value = views.classified

        let slashPath = value.replacingOccurrences(of: "\\", with: "/")
        let lower = slashPath.lowercased()
        let isDrive = slashPath.count >= 3 && slashPath[slashPath.index(after: slashPath.startIndex)] == ":"
        let hasScheme = lower.range(of: #"^[a-z][a-z0-9+.-]*://"#, options: .regularExpression) != nil
        let components = slashPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let isUnsafeShape = slashPath.hasPrefix("/") || slashPath.hasPrefix("~") || value.hasPrefix("\\\\")
            || isDrive || hasScheme || components.contains("..") || components.contains(".")
        let candidate: String
        if isUnsafeShape {
            let withoutQuery = slashPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? slashPath
            let withoutFragment = withoutQuery.split(separator: "#", maxSplits: 1).first.map(String.init) ?? withoutQuery
            guard let basename = withoutFragment.split(separator: "/", omittingEmptySubsequences: true).last,
                  !basename.isEmpty else { return nil }
            candidate = String(basename)
        } else {
            guard !slashPath.hasSuffix("/") else { return nil }
            candidate = slashPath
        }
        guard !candidate.isEmpty, candidate != ".", candidate != "..", !candidate.contains(":"),
              policyViews(candidate, explicitSecrets: explicitSecrets,
                          maxInputBytes: max(4_096, maxBytes), scalarPolicy: .singleLine) != nil else { return nil }
        return boundedUTF8(candidate, maxBytes: maxBytes)
    }

    public static func parentItemID(_ raw: String?, explicitSecrets: [String] = []) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let views = policyViews(value, explicitSecrets: explicitSecrets,
                                      maxInputBytes: 200, scalarPolicy: .singleLine),
              !views.authored.contains("/"), !views.authored.contains("\\"), !views.authored.contains(":"), !views.authored.contains("~"),
              !views.classified.contains("/"), !views.classified.contains("\\"), !views.classified.contains(":"), !views.classified.contains("~"),
              !views.hasHostileDisclosureShape else { return nil }
        return value
    }

    public static func diffPreview(_ raw: String?, explicitSecrets: [String] = [], maxBytes: Int = 16_384, maxLines: Int = 200) -> String? {
        guard let raw else { return nil }
        guard let views = policyViews(raw, explicitSecrets: explicitSecrets,
                                      maxInputBytes: maxBytes, scalarPolicy: .diff),
              !views.hasHostileDisclosureShape else { return "[REDACTED]" }
        let lines = views.authored.split(separator: "\n", omittingEmptySubsequences: false).prefix(maxLines)
        let bounded = boundedUTF8(lines.joined(separator: "\n"), maxBytes: maxBytes)
        return bounded.isEmpty ? nil : bounded
    }

    private static func policyViews(
        _ authored: String,
        explicitSecrets: [String],
        maxInputBytes: Int,
        scalarPolicy: ScalarPolicy
    ) -> PolicyViews? {
        guard !authored.isEmpty, authored.utf8.count <= maxInputBytes,
              let classified = classificationView(authored, maxInputBytes: maxInputBytes),
              let secrets = classifiedExplicitSecrets(explicitSecrets) else { return nil }
        let scalarSafe: (String) -> Bool
        switch scalarPolicy {
        case .singleLine: scalarSafe = isScalarSafe
        case .diff: scalarSafe = isDiffScalarSafe
        }
        guard scalarSafe(authored), scalarSafe(classified),
              SecretRedactor.redact(authored, explicitSecrets: secrets) == authored,
              SecretRedactor.redact(classified, explicitSecrets: secrets) == classified else { return nil }
        return PolicyViews(
            authored: authored,
            classified: classified,
            authoredHostile: containsHostileDisclosureShape(authored),
            classifiedHostile: containsHostileDisclosureShape(classified)
        )
    }

    private static func classifiedExplicitSecrets(_ candidates: [String]) -> [String]? {
        var result: [String] = []
        var seen = Set<String>()
        var work = 0
        for candidate in candidates {
            guard !candidate.isEmpty else { continue }
            work += candidate.utf8.count
            guard work <= explicitSecretWorkBudget else { return nil }
            for value in [candidate, classificationView(candidate, maxInputBytes: explicitSecretWorkBudget)].compactMap({ $0 }) {
                if seen.insert(value).inserted { result.append(value) }
            }
        }
        return result
    }

    /// A single bounded decoder used only for classification. Authored display
    /// bytes are retained by callers. Three layers cover provider nesting; a
    /// fourth still-valid escape fails closed instead of changing meaning later.
    private static func classificationView(_ raw: String, maxInputBytes: Int = 16_384) -> String? {
        guard raw.utf8.count <= maxInputBytes else { return nil }
        var bytes = Array(raw.utf8)
        for _ in 0..<3 {
            var output: [UInt8] = []; output.reserveCapacity(bytes.count)
            var changed = false; var index = 0
            while index < bytes.count {
                if bytes[index] == 0x25, index + 2 < bytes.count,
                   let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2]) {
                    output.append(high << 4 | low); index += 3; changed = true
                } else {
                    output.append(bytes[index]); index += 1
                }
            }
            guard let decoded = String(bytes: output, encoding: .utf8) else { return nil }
            bytes = output
            if !changed { return decoded }
        }
        // Remaining syntactically valid escapes could alter classification.
        if bytes.indices.contains(where: { i in
            bytes[i] == 0x25 && i + 2 < bytes.count && hex(bytes[i + 1]) != nil && hex(bytes[i + 2]) != nil
        }) { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 65...70: return byte - 55
        case 97...102: return byte - 87
        default: return nil
        }
    }

    private static func containsHostileDisclosureShape(_ value: String) -> Bool {
        let slash = value.replacingOccurrences(of: "\\", with: "/")
        let lower = slash.lowercased()
        return lower.contains("/users/") || lower.contains("/home/")
            || lower.contains("/private/") || lower.contains("/var/folders/")
            || lower.contains("file://") || value.contains("\\\\")
            || slash.contains("../")
            || value.range(of: #"(?i)(^|[\s\"'])[a-z]:[/\\]"#, options: .regularExpression) != nil
            || value.range(of: #"(?i)https?://[^\s/@]+:[^\s/@]+@"#, options: .regularExpression) != nil
    }

    private static func isScalarSafe(_ value: String) -> Bool {
        !value.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || bidiScalars.contains($0.value)
        }
    }

    private static func isDiffScalarSafe(_ value: String) -> Bool {
        !value.unicodeScalars.contains {
            (CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t")
                || bidiScalars.contains($0.value)
        }
    }

    private static func boundedUTF8(_ value: String, maxBytes: Int) -> String {
        guard maxBytes > 0, value.utf8.count > maxBytes else { return value }
        var result = ""
        result.reserveCapacity(maxBytes)
        for character in value where result.utf8.count + String(character).utf8.count <= maxBytes { result.append(character) }
        return result
    }
}

/// One tool call's whitelisted detail, as observed from a provider stream.
///
/// Values are BOUNDED AT CONSTRUCTION and the store's sanitizer runs on top —
/// two independent caps, because this struct crosses from translator code that
/// handles raw provider JSON. Translators whitelist per tool and per key.
///
/// A SHELL tool's command crosses under the one key `command` (and, from codex
/// app-server, `cwd` when it differs from the agent's home). This is the
/// host-local channel only — `AgentToolDetailStore` redacts and bounds it, and
/// it never reaches an `AgentRuntimeEvent`, the semantic document or a sync
/// payload (I5). It used to be dropped here too, which left every command row
/// reading "Shell" or "Bash" with nothing to say what ran, while the same
/// command's OUTPUT already crossed as `outputPreview`. Any other tool's body
/// (a delegation prompt, an MCP tool's arguments) still never enters.
public struct AgentToolDetailObservation: Equatable, Sendable {
    public enum FileAction: String, Equatable, Sendable { case add, edit, write, delete, rename, unknown }
    public struct FileChange: Equatable, Sendable {
        public static let maxPathCharacters = 240
        public static let maxDiffCharacters = 2_000
        public let action: FileAction
        public let path: String
        public let renamePath: String?
        public let diffPreview: String?
        /// TR-01 — per-operation line counts, when the provider's own event
        /// supplied enough to measure them (claude's `old_string`/`new_string`,
        /// a codex `changes[].diff` that really is a unified diff). Each is
        /// independently optional: a whole-file write knows its additions and
        /// cannot know what it replaced.
        ///
        /// NUMBERS, not content. This is the same boundary `AgentDiffSource`
        /// draws — counts are safe to carry where a path or a diff body is not
        /// — so a translator may compute these from raw input it must not, and
        /// does not, forward.
        public let addedLines: UInt?
        public let removedLines: UInt?
        /// The counts were measured from a preview that had already been cut to
        /// a byte/line bound, so they are a floor rather than a total.
        public let countsAreLowerBound: Bool
        /// The agent that made this file, when it is not the one whose turn
        /// shows it: a helper's file on its lead's card (`AgentHelperFiles`).
        public let madeBy: UUID?

        public init(
            action: FileAction,
            path: String,
            renamePath: String? = nil,
            diffPreview: String? = nil,
            addedLines: UInt? = nil,
            removedLines: UInt? = nil,
            countsAreLowerBound: Bool = false,
            madeBy: UUID? = nil
        ) {
            self.action = action
            self.path = AgentToolDetailDisplaySanitizer.path(path) ?? ""
            self.renamePath = renamePath.flatMap { AgentToolDetailDisplaySanitizer.path($0) }
            self.diffPreview = AgentToolDetailDisplaySanitizer.diffPreview(diffPreview, maxBytes: Self.maxDiffCharacters, maxLines: 80)
            self.addedLines = addedLines
            self.removedLines = removedLines
            self.countsAreLowerBound = countsAreLowerBound
            self.madeBy = madeBy
        }

        public var hasAnyMeasuredCount: Bool { addedLines != nil || removedLines != nil }
    }
    public enum Phase: Equatable, Sendable {
        case started
        case ended
    }

    public static let maxFieldValueCharacters = 200
    /// A shell command is the row's headline and its expanded body, so it gets
    /// a bound of its own; 200 characters cut an ordinary multi-line command.
    public static let maxCommandCharacters = 4000
    public static let shellCommandKey = "command"
    public static let shellCwdKey = "cwd"
    /// `array_message_agent`'s text, verbatim. Like a shell's command, the one
    /// body that crosses, because the row is about it — and the receiving
    /// agent's transcript already shows the same words as the message card.
    public static let messageTextKey = "message"

    /// The message an `array_message_agent` call sends, from its arguments.
    public static func messageTextField(toolName: String, arguments: [String: Any]) -> (key: String, value: String)? {
        guard ArrayWorkspaceTool(toolName: toolName) == .messageAgent,
              let text = (arguments["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return (key: messageTextKey, value: text)
    }
    public static let maxOutputCharacters = 2000
    public static let maxFields = 6

    public let phase: Phase
    public let toolName: String?
    /// Whitelisted (key, value) pairs, e.g. ("query", "recent sports headline").
    public let fields: [(key: String, value: String)]
    public let outputPreview: String?
    public let exitCode: Int?
    public let fileChanges: [FileChange]
    public let parentItemID: String?
    /// An ended shell's outcome when it is not simply "exited": timed out,
    /// interrupted, or moved to the background by its harness.
    public let shellOutcome: AgentShellStatus?
    /// The provider's OWN measurement of the call (codex app-server's
    /// `durationMs`). Preferred over the gap between two observation instants,
    /// which measures when frames arrived — codex app-server emits a quick
    /// command's start and end in the same millisecond, so that gap read 0.0s
    /// whatever the command took.
    public let reportedDuration: TimeInterval?
    /// Full locations of the files in `fileChanges`, host-local like the
    /// activity channel's target: the card's thumbnail and open action need the
    /// real file, and `fileChanges` keeps only basenames. Every changed file is
    /// here, not just the first (a codex patch, a shell that made several).
    public let affectedFiles: [URL]
    public let observedAt: Date

    public init(
        phase: Phase,
        toolName: String? = nil,
        fields: [(key: String, value: String)] = [],
        outputPreview: String? = nil,
        exitCode: Int? = nil,
        fileChanges: [FileChange] = [],
        parentItemID: String? = nil,
        shellOutcome: AgentShellStatus? = nil,
        reportedDuration: TimeInterval? = nil,
        affectedFiles: [URL] = [],
        observedAt: Date
    ) {
        self.phase = phase
        self.toolName = toolName.map { String($0.prefix(80)) }
        self.fields = fields.prefix(Self.maxFields).map {
            let limit = $0.key == Self.shellCommandKey ? Self.maxCommandCharacters : Self.maxFieldValueCharacters
            return (key: String($0.key.prefix(48)), value: String($0.value.prefix(limit)))
        }
        self.outputPreview = outputPreview.map { String($0.prefix(Self.maxOutputCharacters)) }
        self.exitCode = exitCode
        self.fileChanges = Array(fileChanges.prefix(24))
        self.parentItemID = AgentToolDetailDisplaySanitizer.parentItemID(parentItemID)
        self.shellOutcome = shellOutcome
        self.reportedDuration = reportedDuration.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.affectedFiles = Array(affectedFiles.filter(\.isFileURL).prefix(24))
        self.observedAt = observedAt
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.phase == rhs.phase && lhs.toolName == rhs.toolName
            && lhs.fields.elementsEqual(rhs.fields, by: { $0.key == $1.key && $0.value == $1.value })
            && lhs.outputPreview == rhs.outputPreview && lhs.exitCode == rhs.exitCode
            && lhs.fileChanges == rhs.fileChanges && lhs.parentItemID == rhs.parentItemID
            && lhs.shellOutcome == rhs.shellOutcome && lhs.reportedDuration == rhs.reportedDuration
            && lhs.affectedFiles == rhs.affectedFiles && lhs.observedAt == rhs.observedAt
    }
}

/// Deterministically folds private provider observations and normalized runtime
/// lifecycle events into one host-local location snapshot. It does not own or
/// alter the existing lifecycle classifier.
public struct AgentLocationProjector: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var staleAfter: TimeInterval

        public init(staleAfter: TimeInterval = 30) {
            self.staleAfter = max(0, staleAfter)
        }
    }

    public let home: AgentHome
    public private(set) var whereDirectory: URL
    public private(set) var lastUsefulActivity: AgentObservedActivity?

    private let configuration: Configuration
    private var currentActivity: AgentObservedActivity?
    private var lastWhereObservedAt: Date?
    private var locallyObservedItemIds: Set<String> = []
    /// S3: tools the provider has opened and not closed. While one is open the
    /// current What does not expire — a quiet `bash` that runs for minutes is
    /// still running, and expiring its verb made the row read "Responding".
    private var openToolItemIds: Set<String> = []

    public init(
        home: AgentHome,
        whereDirectory: URL,
        configuration: Configuration = Configuration()
    ) {
        self.home = home
        self.whereDirectory = whereDirectory.standardizedFileURL
        self.configuration = configuration
    }

    /// Ingest private host-only evidence. A tool target changes What only; Where
    /// changes only through the explicit working-directory case.
    public mutating func ingest(_ observation: AgentRuntimeObservation) {
        switch observation {
        case .workingDirectory(let directory, let observedAt):
            guard lastWhereObservedAt.map({ observedAt >= $0 }) ?? true else { return }
            whereDirectory = directory.standardizedFileURL
            lastWhereObservedAt = observedAt

        case .toolActivity(let itemId, let activity):
            locallyObservedItemIds.insert(itemId)
            setActivity(activity, useful: true)

        case .threadId:
            // A provider session id is host-local persistence state, not a Home
            // / Where / What fact. The supervisor persists it; the projector has
            // nothing to fold in.
            break

        case .providerSessionId:
            // Same reasoning as `.threadId`: host-local persistence state, not
            // a Home / Where / What fact.
            break

        case .resolvedModel:
            // Same reasoning again: the model behind an alias is host-local
            // persistence state feeding the context meter's denominator, not a
            // Home / Where / What fact.
            break

        case .toolDetail:
            // Argument/output detail for `AgentToolDetailStore`, not a Home /
            // Where / What fact. The host consumes it; the projector ignores it
            // (same shape as `.threadId`).
            break

        case .providerTitle:
            // The harness's session title feeds agent naming, not Home / Where /
            // What.
            break

        case .advertisedCommands:
            // The harness's own slash-command list, feeding the command
            // classifier. Host-local capability state, not a Home / Where /
            // What fact.
            break

        case .accountQuota:
            // An account-scoped quota reading is not a Home / Where / What fact,
            // and it is not this agent's state at all — the supervisor files it
            // by harness. Same shape as `.threadId`.
            break

        case .providerRetry:
            // Turn presence (`AgentTurnPresence.noteRetry`), not location.
            break
        }
    }

    /// Ingest the existing normalized lifecycle stream without copying any body
    /// fields into What. Raw error/reasoning/assistant text is intentionally ignored.
    public mutating func ingest(_ event: AgentRuntimeEvent, at now: Date) {
        switch event {
        case .sessionStateChanged(let state):
            switch state {
            case .starting, .running:
                setLifecycle(.thinking, at: now)
            case .ready, .waiting:
                setLifecycle(.waiting, at: now)
            case .stopped:
                openToolItemIds.removeAll(keepingCapacity: true)
                setLifecycle(.interrupted, at: now)
            case .error:
                setLifecycle(.failed, at: now)
            }

        case .turnStarted:
            locallyObservedItemIds.removeAll(keepingCapacity: true)
            openToolItemIds.removeAll(keepingCapacity: true)
            setLifecycle(.thinking, at: now)

        case .turnCompleted(_, _, let outcome, _):
            locallyObservedItemIds.removeAll(keepingCapacity: true)
            openToolItemIds.removeAll(keepingCapacity: true)
            switch outcome {
            case .completed:
                setLifecycle(.completed, at: now)
            case .failed:
                setLifecycle(.failed, at: now)
            case .interrupted, .cancelled:
                setLifecycle(.interrupted, at: now)
            }

        case .itemStarted(_, let itemId, let kind, let title):
            if kind.isPresenceTool { openToolItemIds.insert(itemId) }
            // Pi's private observation is emitted first on the same serial queue.
            // Do not immediately overwrite its path-bearing activity with the
            // generic normalized event for the same item.
            guard locallyObservedItemIds.remove(itemId) == nil else { return }
            setActivity(AgentObservedActivity(
                operation: Self.operation(for: kind, title: title),
                targetPath: nil,
                startedAt: now,
                updatedAt: now,
                evidenceSource: .lifecycleEvent), useful: true)

        case .itemCompleted(_, let itemId, _, let status):
            locallyObservedItemIds.remove(itemId)
            openToolItemIds.remove(itemId)
            switch status {
            case .failed, .declined:
                setLifecycle(.failed, at: now)
            case .completed:
                setLifecycle(.thinking, at: now)
            case .inProgress:
                break
            }

        case .contentDelta(_, _, let streamKind, _):
            // Observe only the shape, never the body. Repeated deltas deduplicate
            // semantically in setActivity and therefore do not churn timestamps.
            switch streamKind {
            case .assistant, .reasoning:
                setLifecycle(.thinking, at: now)
            case .commandOutput:
                setLifecycle(.running, at: now)
            }

        case .requestOpened, .userInputRequested:
            setLifecycle(.waiting, at: now)

        case .requestResolved, .userInputResolved:
            setLifecycle(.thinking, at: now)

        case .runtimeError:
            openToolItemIds.removeAll(keepingCapacity: true)
            setLifecycle(.failed, at: now)

        case .compactionChanged(_, let event):
            switch event.phase {
            case .requested, .running:
                setLifecycle(.thinking, at: now)
            case .failed:
                setLifecycle(.failed, at: now)
            case .cancelled, .indeterminate:
                setLifecycle(.interrupted, at: now)
            case .succeeded:
                setLifecycle(.waiting, at: now)
            }

        case .tokenUsageUpdated, .contextWindowUpdated, .childAgentSpawned, .semanticSignal:
            break
        }
    }

    /// Current projection at a caller-supplied clock. Expiry removes only What;
    /// Home, Where, lifecycle state, and the retained last useful tool activity
    /// remain independently owned facts.
    public func snapshot(at now: Date) -> AgentLocationSnapshot {
        let visible: AgentObservedActivity?
        let toolOpen = !openToolItemIds.isEmpty
        if let currentActivity,
           toolOpen || now.timeIntervalSince(currentActivity.updatedAt) < configuration.staleAfter {
            visible = currentActivity
        } else {
            visible = nil
        }
        return AgentLocationSnapshot(
            home: home,
            whereDirectory: whereDirectory,
            what: visible,
            // An open tool's What holds until the tool closes.
            whatExpiresAt: toolOpen ? nil : visible.map {
                $0.updatedAt.addingTimeInterval(configuration.staleAfter)
            },
            lastUsefulWhat: lastUsefulActivity)
    }

    private mutating func setLifecycle(_ operation: AgentObservedActivity.Operation, at now: Date) {
        setActivity(AgentObservedActivity(
            operation: operation,
            targetPath: nil,
            startedAt: now,
            updatedAt: now,
            evidenceSource: .lifecycleEvent), useful: false)
    }

    private mutating func setActivity(_ activity: AgentObservedActivity, useful: Bool) {
        guard currentActivity.map({ activity.updatedAt >= $0.updatedAt }) ?? true else { return }
        guard !Self.sameMeaning(currentActivity, activity) else { return }
        currentActivity = activity
        if useful { lastUsefulActivity = activity }
    }

    private static func sameMeaning(
        _ lhs: AgentObservedActivity?,
        _ rhs: AgentObservedActivity
    ) -> Bool {
        guard let lhs else { return false }
        return lhs.operation == rhs.operation
            && lhs.targetPath == rhs.targetPath
            && lhs.evidenceSource == rhs.evidenceSource
    }

    private static func operation(
        for kind: ItemKind,
        title: String?
    ) -> AgentObservedActivity.Operation {
        if let title {
            switch title.lowercased() {
            case "read", "cat":
                return .reading
            case "edit", "write", "multiedit", "apply_patch", "applypatch":
                return .editing
            case "bash", "shell", "run", "exec", "execute_command":
                return .running
            case "grep", "find", "ls", "glob", "search", "web_search", "websearch", "web":
                return .searching
            default:
                break
            }
        }
        switch kind {
        case .fileChange:
            return .editing
        case .webSearch:
            return .searching
        case .reasoning, .assistantMessage, .plan:
            return .thinking
        case .error:
            return .failed
        case .commandExecution, .mcpToolCall:
            return .inspecting
        case .compaction:
            // A boundary is bookkeeping, not a place the agent is working.
            return .thinking
        case .subagent:
            // A parent delegating is still working; the CHILD's own location is
            // projected from the child's stream, not inferred from this row.
            return .thinking
        case .unknown:
            // A kind a newer build wrote. "Working" is the only honest answer
            // here; guessing a specific location would be a fabrication.
            return .thinking
        }
    }
}
