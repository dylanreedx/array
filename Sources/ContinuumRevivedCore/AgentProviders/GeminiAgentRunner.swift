import ContinuumRevivedAgentContent
import Foundation

/// Pure configuration, catalogue parsing and launch arguments for the Gemini
/// harness, plus the macOS persistent ACP runner.
///
/// Gemini runs on Google's Antigravity CLI (`agy`), not on Gemini CLI: Google
/// stopped serving personal accounts in Gemini CLI on 2026-06-18, and Gemini 4
/// ships only in `agy`. Array never asks for or stores credentials; `agy` owns
/// its sign-in (OS keyring), and Array only observes whether it is signed in.
public enum GeminiCLIBackend {
    /// The executable Array runs. Users see "Gemini"; Settings and readiness
    /// text name the CLI as Antigravity's `agy`.
    public static let executableName = "agy"
    /// `agy models`: one `<id>\t<name>` line per model the signed-in account can
    /// use, exit 0. Signed out it exits 1 ("Please sign in to view available
    /// models"), which is the readiness signal (measured on agy 1.5.26).
    public static let modelProbeArguments = ["models"]
    /// The catalogue provider segment: `google/<agy id>`.
    public static let catalogueProvider = "google"
    /// How to sign in, in the CLI's own flow.
    public static let signInInstruction = "run `agy` in a terminal and sign in there"

    /// What one `agy models` run told us. The catalogue's readiness and the
    /// onboarding row both read this, so they cannot disagree.
    public enum ModelsAnswer: Sendable {
        case ready(AgentHarnessCatalogSnapshot)
        /// agy itself asked for a sign-in: the only answer that means signed out.
        case signedOut
        /// agy answered, with no Gemini model for this account.
        case noGeminiModels
        /// agy did not answer. It could be offline, signed out or broken.
        case failed(String)

        /// `output` is stdout of a clean exit, `failure` the text of a failed one.
        public init(output: String?, failure: String?, hung: Bool) {
            if let output {
                self = GeminiCLIBackend.parseModelsListing(output).map { .ready($0) } ?? .noGeminiModels
            } else if !hung, GeminiCLIBackend.isSignedOutAnswer(failure ?? "") {
                self = .signedOut
            } else {
                self = .failed(hung ? AgentModelCatalog.notRespondingReason : GeminiCLIBackend.modelsFailureReason(failure))
            }
        }
    }

    /// Whether a failed `agy models` is agy's own signed-out answer.
    public static func isSignedOutAnswer(_ output: String) -> Bool {
        output.localizedCaseInsensitiveContains("please sign in")
    }

    /// The readiness text for any other failed `agy models`: agy's last line,
    /// minus its "Fetching available models..." preamble.
    public static func modelsFailureReason(_ output: String?) -> String {
        let line = (output ?? "").split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty && !$0.hasPrefix("Fetching available models") }
        guard let line else { return "agy models failed" }
        return "agy models failed: " + SecretRedactor.redactLocalDiagnostics(String(line.prefix(200)))
    }

    /// Canonical effort order matching `agy --effort` and Codex/Claude pickers.
    public static let canonicalEffortOrder = ["none", "low", "medium", "high", "xhigh", "max"]

    /// `google/<id>` catalogue id -> the exact `agy` model id.
    public static func modelArgument(forCatalogId id: String) -> String {
        guard let slash = id.firstIndex(of: "/") else { return id }
        return String(id[id.index(after: slash)...])
    }

    /// Outcome of resolving a Gemini catalogue id + thinking level against the
    /// loaded catalogue. Never invents or forwards a bare base id (`gemini-4-neon`)
    /// when the catalogue has not loaded yet.
    public enum ResolvedModelArgument: Equatable, Sendable {
        /// Exact verbatim `agy` model id to send to `session/set_model`, plus
        /// the effective effort level (nil for standalone/legacy models).
        case resolved(modelId: String, effectiveThinking: String?)
        /// Catalogue has not loaded Gemini models yet (or does not list this
        /// bare id); callers must refuse launch with `reason` instead of
        /// sending an unverified bare id to `agy`.
        case catalogNotLoaded(reason: String)
    }

    /// Resolves a Gemini catalogue id + selected effort against the loaded
    /// `AgentHarnessCatalogSnapshot`.
    /// - Legacy suffixed ids (`google/gemini-4-hydrogen-low`) are already exact
    ///   and resolve immediately even before the catalogue loads.
    /// - When the catalogue is empty/unloaded, bare base ids return
    ///   `.catalogNotLoaded` so the supervisor refuses launch cleanly instead
    ///   of sending an invalid bare id to `agy`.
    /// - When the model has `effortLevels`, returns the exact suffixed `agy` id
    ///   along with `effectiveThinking` so the supervisor can persist any
    ///   clamped effort back onto the record.
    public static func resolveModelArgument(
        forCatalogId id: String,
        thinking: String?,
        catalog: AgentHarnessCatalogSnapshot
    ) -> ResolvedModelArgument {
        let bare = modelArgument(forCatalogId: id)
        if splitEffortVariant(rawId: bare) != nil {
            return .resolved(modelId: bare, effectiveThinking: nil)
        }
        guard !catalog.models.isEmpty else {
            return .catalogNotLoaded(
                reason: "Gemini model list has not loaded yet. Wait for Antigravity (agy) to finish checking models and try again.")
        }
        if let efforts = catalog.effortLevels[id], !efforts.isEmpty {
            let chosen: String
            if let thinking, efforts.contains(thinking) {
                chosen = thinking
            } else if efforts.contains(AgentModelConfig.defaultThinking) {
                chosen = AgentModelConfig.defaultThinking
            } else {
                chosen = efforts[0]
            }
            return .resolved(modelId: "\(bare)-\(chosen)", effectiveThinking: chosen)
        }
        if catalog.models.contains(id) {
            return .resolved(modelId: bare, effectiveThinking: nil)
        }
        return .catalogNotLoaded(
            reason: "Gemini model \"\(bare)\" is not in the loaded Antigravity (agy) model list. Choose an available Gemini model in the composer.")
    }

    /// Resolves a Gemini catalogue id + selected effort into the exact `agy`
    /// `modelId` that `session/set_model` expects (e.g. `google/gemini-4-neon`
    /// + `high` -> `gemini-4-neon-high`). Standalone models without effort
    /// variants (like `gemini-pro-orchestrator-neon`) and already-suffixed
    /// legacy ids pass through verbatim.
    public static func modelArgument(
        forCatalogId id: String,
        thinking: String?,
        supportedEfforts: [String]?
    ) -> String {
        let bare = modelArgument(forCatalogId: id)
        guard let efforts = supportedEfforts, !efforts.isEmpty else { return bare }
        if let thinking, efforts.contains(thinking) {
            return "\(bare)-\(thinking)"
        }
        if efforts.contains(AgentModelConfig.defaultThinking) {
            return "\(bare)-\(AgentModelConfig.defaultThinking)"
        }
        return "\(bare)-\(efforts[0])"
    }

    /// Splits an effort-suffixed `agy` id (`gemini-4-neon-high` or
    /// `google/gemini-4-neon-high`) into its base stem (`gemini-4-neon`) and
    /// effort token (`high`). Returns nil for standalone models such as
    /// `gemini-pro-orchestrator-neon`.
    public static func splitEffortVariant(rawId: String) -> (base: String, effort: String)? {
        let bare = modelArgument(forCatalogId: rawId)
        guard bare.hasPrefix("gemini-") else { return nil }
        for effort in canonicalEffortOrder {
            let suffix = "-\(effort)"
            if bare.hasSuffix(suffix) {
                let stem = String(bare.dropLast(suffix.count))
                if stem.count > "gemini-".count {
                    return (stem, effort)
                }
            }
        }
        return nil
    }

    /// Strips a matching trailing `(High)` / `(XHigh)` tag from an `agy models`
    /// display name when decomposing effort variants into a base model + effort
    /// picker.
    private static func stripEffortTag(fromDisplayName name: String, effort: String) -> String? {
        guard name.hasSuffix(")"), let open = name.lastIndex(of: "(") else { return nil }
        let tag = name[name.index(after: open)..<name.index(before: name.endIndex)]
            .trimmingCharacters(in: .whitespaces)
        guard tag.lowercased() == effort.lowercased() else { return nil }
        let base = name[..<open].trimmingCharacters(in: .whitespaces)
        return base.isEmpty ? nil : base
    }

    /// Parses `agy models` output. `agy` also lists models served by other
    /// vendors (Claude); those stay on their own harness, so only `gemini-*`
    /// ids are offered here. Effort-suffixed families (`gemini-4-neon-{low,
    /// medium,high,xhigh}`) are grouped into one base model (`google/gemini-4-neon`)
    /// with sorted `effortLevels` so Gemini shares the same model + effort
    /// composer UI as Claude Code and Codex, while `modelArgument(forCatalogId:
    /// thinking:supportedEfforts:)` reconstructs the exact verbatim `agy` id
    /// for `session/set_model`.
    public static func parseModelsListing(_ text: String) -> AgentHarnessCatalogSnapshot? {
        var rawRows: [(id: String, displayName: String?)] = []
        var seenRawIds: Set<String> = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let columns = rawLine.split(separator: "\t", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard let id = columns.first, id.hasPrefix("gemini-"), !id.contains(" ") else { continue }
            guard seenRawIds.insert(id).inserted else { continue }
            let name = columns.count == 2 && !columns[1].isEmpty ? columns[1] : nil
            rawRows.append((id: id, displayName: name))
        }
        guard !rawRows.isEmpty else { return nil }

        var variantCountByBase: [String: Int] = [:]
        for row in rawRows {
            if let split = splitEffortVariant(rawId: row.id) {
                variantCountByBase[split.base, default: 0] += 1
            }
        }

        var models: [String] = []
        var displayNames: [String: String] = [:]
        var effortSets: [String: Set<String>] = [:]

        for row in rawRows {
            if let split = splitEffortVariant(rawId: row.id),
               (variantCountByBase[split.base, default: 0] >= 2
                || row.displayName.flatMap({ stripEffortTag(fromDisplayName: $0, effort: split.effort) }) != nil) {
                let qualifiedBase = "\(catalogueProvider)/\(split.base)"
                if !models.contains(qualifiedBase) {
                    models.append(qualifiedBase)
                }
                if displayNames[qualifiedBase] == nil,
                   let rawName = row.displayName,
                   let baseName = stripEffortTag(fromDisplayName: rawName, effort: split.effort) {
                    displayNames[qualifiedBase] = baseName
                }
                effortSets[qualifiedBase, default: []].insert(split.effort)
            } else {
                let qualified = "\(catalogueProvider)/\(row.id)"
                if !models.contains(qualified) {
                    models.append(qualified)
                }
                if let rawName = row.displayName {
                    displayNames[qualified] = rawName
                }
            }
        }

        var effortLevels: [String: [String]] = [:]
        for (modelId, set) in effortSets {
            effortLevels[modelId] = canonicalEffortOrder.filter { set.contains($0) }
        }

        return AgentHarnessCatalogSnapshot(
            harness: .gemini,
            readiness: .ready,
            models: models,
            displayNames: displayNames,
            effortLevels: effortLevels)
    }

    /// CLI arguments for launching `agy acp`. Permissions are skipped for parity
    /// with Claude Code (`bypassPermissions`) and Codex (`approval_policy=never`):
    /// Array's own grants gate its tools. Any request agy still raises is
    /// surfaced through `session/request_permission`.
    public static func acpArguments(extraArgs: [String] = []) -> [String] {
        ["acp", "--dangerously-skip-permissions"] + extraArgs
    }

    /// Serializes an `AgentPrompt` into ACP `ContentBlock[]` items.
    public static func promptBlocks(for prompt: AgentPrompt) -> [[String: Any]] {
        var blocks: [[String: Any]] = []
        var textSegments: [String] = []
        if !prompt.providerText.isEmpty {
            textSegments.append(prompt.providerText)
        }
        for fileRef in prompt.fileReferences {
            blocks.append([
                "type": "resource_link",
                "uri": fileRef.fileURL.absoluteString,
                "name": fileRef.displayName,
                "mimeType": fileRef.contentType
            ])
        }
        for image in prompt.imageAttachments {
            if let data = try? Data(contentsOf: image.fileURL) {
                let mime = image.metadata.contentType ?? Self.inferredImageMimeType(for: image.fileURL)
                blocks.append([
                    "type": "image",
                    "data": data.base64EncodedString(),
                    "mimeType": mime
                ])
            } else {
                textSegments.append(image.piPathReference)
            }
        }
        if !textSegments.isEmpty || blocks.isEmpty {
            blocks.insert([
                "type": "text",
                "text": textSegments.joined(separator: "\n")
            ], at: 0)
        }
        return blocks
    }

    private static func inferredImageMimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        default: return "image/png"
        }
    }
}

#if os(macOS)
import Darwin

private final class GeminiStderrTail: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let cap = 32_768

    func append(_ chunk: Data) {
        lock.withLock {
            data.append(chunk)
            if data.count > cap {
                data.removeFirst(data.count - cap)
            }
        }
    }

    func string() -> String {
        lock.withLock { String(decoding: data, as: UTF8.self) }
    }
}

public final class GeminiAgentRunner: AgentIdleExitReporting, @unchecked Sendable {
    public struct Config: Sendable {
        public var model: String
        /// Optional catalogue id (e.g. `google/gemini-4-neon`) used for
        /// transcript/context-meter metadata lookups when `model` is an
        /// effort-suffixed `agy` wire id (`gemini-4-neon-high`).
        public var catalogModel: String?
        public var cwd: URL
        public var sessionId: String?
        public var extraArgs: [String]
        public var workspaceMCP: WorkspaceMCPConfiguration?
        public var processOwner: String?
        public var handshakeTimeout: TimeInterval
        public var promptTimeout: TimeInterval
        /// Array's host text (reply and personal rules), read at each process
        /// launch like Claude's and Codex's. Joined after the workspace guidance
        /// in agy's one `systemPrompt.append`.
        public var hostInstructions: @Sendable () -> String? = { nil }
        /// The Managed lead brief, set only for a top-level lead whose captured
        /// mode is Managed. agy has no SessionStart hook, so the brief rides the
        /// session's `systemPrompt.append` instead of Claude/Codex's
        /// `additionalContext`. A mode change relaunches the process, and the
        /// relaunched session carries the new mode's text.
        public var managedLeadBrief: String?

        public init(
            model: String,
            catalogModel: String? = nil,
            cwd: URL,
            sessionId: String? = nil,
            extraArgs: [String] = [],
            workspaceMCP: WorkspaceMCPConfiguration? = nil,
            processOwner: String? = nil,
            handshakeTimeout: TimeInterval = 30,
            promptTimeout: TimeInterval = 86_400
        ) {
            self.model = model
            self.catalogModel = catalogModel
            self.cwd = cwd
            self.sessionId = sessionId
            self.extraArgs = extraArgs
            self.workspaceMCP = workspaceMCP
            self.processOwner = processOwner
            self.handshakeTimeout = handshakeTimeout
            self.promptTimeout = promptTimeout
        }
    }

    /// agy's own seam for host text, advertised in `initialize` as
    /// `_meta.antigravity.systemPrompt.append` and read from a session's
    /// `_meta` (agy 1.5.26 logs "'append' key must be a string" otherwise).
    /// Carries what Claude's `--append-system-prompt` carries: the workspace
    /// guidance (a lean helper's rides its MCP instructions instead), then a
    /// Managed lead's brief, then the host text. Nil when there is none.
    public static func systemPromptMeta(workspaceMCP: WorkspaceMCPConfiguration?, managedLeadBrief: String? = nil,
                                        hostInstructions: String?) -> [String: Any]? {
        let guidance = workspaceMCP.map { $0.leanHelper ? [] : [WorkspaceMCPConfiguration.agentGuidance(lightHelpers: false)] } ?? []
        let appended = (guidance + [managedLeadBrief, hostInstructions].compactMap { $0 }).joined(separator: "\n\n")
        return appended.isEmpty ? nil : ["antigravity": ["systemPrompt": ["append": appended]]]
    }

    public enum RunError: Error, CustomStringConvertible, AgentRunFailureDescribing {
        case launchFailed(String)
        case protocolFailure(method: String, message: String, stderr: String)
        case exitedMidTurn(stderr: String)

        public var description: String {
            switch self {
            case .launchFailed(let message):
                return "launchFailed(\(SecretRedactor.redactLocalDiagnostics(message)))"
            case let .protocolFailure(method, message, _):
                return "protocolFailure(\(method): \(SecretRedactor.redactLocalDiagnostics(message)))"
            case .exitedMidTurn(let stderr):
                return "exitedMidTurn(\(SecretRedactor.redactLocalDiagnostics(stderr)))"
            }
        }

        public var userFacingDescription: String {
            switch self {
            case .launchFailed(let message):
                return "Gemini could not start: \(SecretRedactor.redactLocalDiagnostics(message))"
            case let .protocolFailure(_, message, _) where message.localizedCaseInsensitiveContains("authentication required"):
                return "Gemini is signed out. To sign in, \(GeminiCLIBackend.signInInstruction)."
            case let .protocolFailure(_, message, stderr):
                let clean = AgentFailureText.providerMessage(message) ?? SecretRedactor.redactLocalDiagnostics(message)
                if !clean.isEmpty {
                    return "Gemini reported an error: \(clean)"
                }
                return AgentFailureText.stderrTail(stderr).map { "Gemini failed: \($0)" } ?? "Gemini failed."
            case .exitedMidTurn(let stderr):
                let head = "Gemini exited before finishing the turn"
                return AgentFailureText.stderrTail(stderr).map { "\(head): \($0)" } ?? "\(head)."
            }
        }

        public var isProcessLoss: Bool {
            if case .exitedMidTurn = self { return true }
            return false
        }
    }

    public let config: Config
    private let queue = DispatchQueue(label: "continuum.gemini-agent-runner")
    private var child: ProcessGroupChild?
    private var transport: GeminiACPTransport?
    private var stderrTail: GeminiStderrTail?
    private var translator: GeminiEventTranslator
    private var activeSessionId: String?
    private var activeEventSink: (@Sendable (AgentRuntimeEvent) -> Void)?
    private var inFlightTurn = false
    private var stopRequested = false
    /// Set when agy no longer had the stored session and a fresh one replaced
    /// it; the next turn tells the user once.
    private var replacedLostSession = false

    /// The turn a cancel may be written for: set once its `session/prompt` is in
    /// agy's hands, cleared when its run ends. `session/cancel` names only the
    /// session, so "is it still that turn" is asked under the transport's write
    /// lock: the next turn's prompt cannot be written ahead of the cancel. The
    /// lock here is held only to read or set the turn, never across a write, so
    /// a write agy is not reading cannot hold up the run's end. Never taken
    /// while holding either queue.
    private struct InterruptibleTurn {
        let id: UUID
        let sessionId: String
        let transport: GeminiACPTransport
        /// A cancel was sent, so this turn's end is an interrupt, not an exit.
        var cancelSent = false
    }
    private let interruptLock = NSLock()
    private var interruptibleTurn: InterruptibleTurn?

    private var spawnRequestHandler: (@Sendable (SpawnRequest) -> Void)?
    private var runtimeObservationHandler: (@Sendable (AgentRuntimeObservation) -> Void)?
    private var steerDispositionHandler: (@Sendable (UUID, AgentSteerDisposition) -> Void)?
    private var idleExitHandler: (@Sendable (Int32, String?, Bool) -> Void)?
    private var observedAdvertisedCommands: Set<String>?

    public init(config: Config) {
        self.config = config
        let qualified = config.catalogModel ?? (config.model.contains("/") ? config.model : "google/\(config.model)")
        self.translator = GeminiEventTranslator(workingDirectory: config.cwd, activeModel: qualified)
    }

    // MARK: - Executable Resolution & Child Environment

    public static func resolvedCommand(
        pathDirs: [String],
        extraDirs: [String],
        fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> PiAgentRunner.ResolvedCommand {
        let detector = ToolDetector(fileExists: fileExists)
        let name = GeminiCLIBackend.executableName
        if let found = detector.locate(name, in: pathDirs + extraDirs) {
            return PiAgentRunner.ResolvedCommand(executable: found, prefixArgs: [])
        }
        return PiAgentRunner.ResolvedCommand(executable: "/usr/bin/env", prefixArgs: [name])
    }

    public static func liveResolvedCommand() -> PiAgentRunner.ResolvedCommand {
        let pathDirs = ToolDetector.splitPath(ProcessInfo.processInfo.environment["PATH"] ?? "")
        return resolvedCommand(pathDirs: pathDirs, extraDirs: PiAgentRunner.liveExtraDirs())
    }

    public static func liveCLIAvailable() -> Bool {
        liveResolvedCommand().prefixArgs.isEmpty
    }

    public static func childEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        extraDirs: [String]? = nil,
        processOwner: String? = nil
    ) -> [String: String] {
        var env = PiAgentRunner.childEnvironment(
            base: base,
            extraDirs: extraDirs ?? PiAgentRunner.liveExtraDirs(),
            processOwner: processOwner
        )
        env["NO_COLOR"] = "1"
        for key in ["ARRAY_WORKSPACE_MCP_ENDPOINT", "ARRAY_WORKSPACE_AGENT_ID", "ARRAY_WORKSPACE_MCP_TOKEN_FILE"] {
            env.removeValue(forKey: key)
        }
        return env
    }

    // MARK: - Runner State & Capabilities

    /// Checks only: runs after agy is spawned and before the runner owns it,
    /// the window a Stop can land in with no child to end.
    public var beforeChildInstallForChecks: (@Sendable () -> Void)?

    // Lock order: the transport delivers lines while holding its own queue and
    // then takes this one (`handleIncomingLine`), so nothing here may call the
    // transport while holding this queue. Copy it out, then ask (as
    // CodexAgentRunner does).
    private func liveTransport() -> GeminiACPTransport? {
        let candidate = queue.sync { stopRequested ? nil : transport }
        return candidate?.isOpen == true ? candidate : nil
    }

    public var isSessionRunning: Bool {
        liveTransport() != nil
    }

    public var advertisedCommandNames: Set<String>? {
        queue.sync { observedAdvertisedCommands }
    }

    public var canRespondToRequests: Bool {
        liveTransport() != nil
    }

    public var acceptsSteerNow: Bool { false }
    public var hasBackgroundWork: Bool { false }

    public func observeSpawnRequests(_ handler: @escaping @Sendable (SpawnRequest) -> Void) {
        queue.sync { spawnRequestHandler = handler }
    }

    public func observeRuntimeObservations(_ handler: @escaping @Sendable (AgentRuntimeObservation) -> Void) {
        queue.sync {
            runtimeObservationHandler = handler
            wireTranslatorCallbacksLocked()
        }
    }

    public func observeSteerDispositions(_ handler: @escaping @Sendable (UUID, AgentSteerDisposition) -> Void) {
        queue.sync { steerDispositionHandler = handler }
    }

    public func observeIdleExit(_ handler: @escaping @Sendable (Int32, String?, Bool) -> Void) {
        queue.sync { idleExitHandler = handler }
    }

    private func wireTranslatorCallbacksLocked() {
        let external = runtimeObservationHandler
        translator.onRuntimeObservation = { [weak self] observation in
            if case let .advertisedCommands(names) = observation {
                self?.observedAdvertisedCommands = Set(names)
            }
            external?(observation)
        }
    }

    // MARK: - Turn Lifecycle

    public func run(
        prompt: AgentPrompt,
        onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void
    ) throws {
        let activeTransport = try ensureSessionStarted(onEvent: onEvent)
        let sessionId: String = try queue.sync {
            guard !stopRequested else { throw AgentRunStopped() }
            guard let id = activeSessionId else {
                throw RunError.launchFailed("ACP session did not establish a sessionId")
            }
            inFlightTurn = true
            activeEventSink = onEvent
            for event in translator.beginTurn() {
                onEvent(event)
            }
            if replacedLostSession {
                replacedLostSession = false
                for event in translator.lostSessionNotice(newSessionId: id) {
                    onEvent(event)
                }
            }
            return id
        }

        let turn = InterruptibleTurn(id: UUID(), sessionId: sessionId, transport: activeTransport)
        defer {
            interruptLock.withLock {
                if interruptibleTurn?.id == turn.id { interruptibleTurn = nil }
            }
            queue.sync {
                inFlightTurn = false
                activeEventSink = nil
            }
        }

        let blocks = GeminiCLIBackend.promptBlocks(for: prompt)
        do {
            let response = try activeTransport.sendRequest(
                method: "session/prompt",
                params: [
                    "sessionId": sessionId,
                    "prompt": blocks
                ],
                timeout: config.promptTimeout,
                onSent: { interruptLock.withLock { interruptibleTurn = turn } }
            )
            let wasStopped = queue.sync { stopRequested }
            if wasStopped {
                throw AgentRunStopped()
            }
            queue.sync {
                for event in translator.completeTurn(promptResponse: response) {
                    onEvent(event)
                }
            }
        } catch let stopped as AgentRunStopped {
            throw stopped
        } catch let closed as GeminiACPTransport.TransportClosedError {
            let wasInterrupted = interruptLock.withLock { interruptibleTurn?.cancelSent == true }
            let (wasStopped, stderr) = queue.sync { (stopRequested, stderrTail?.string() ?? "") }
            if wasStopped {
                throw AgentRunStopped(detail: AgentFailureText.stderrTail(stderr) ?? closed.detail)
            }
            if wasInterrupted {
                queue.sync {
                    for event in translator.completeTurn(promptResponse: ["stopReason": "cancelled"]) {
                        onEvent(event)
                    }
                }
                return
            }
            throw RunError.exitedMidTurn(stderr: stderr)
        } catch let rpc as GeminiACPTransport.RPCError {
            let wasInterrupted = interruptLock.withLock { interruptibleTurn?.cancelSent == true }
            let (wasStopped, stderr) = queue.sync { (stopRequested, stderrTail?.string() ?? "") }
            if wasStopped {
                throw AgentRunStopped(detail: rpc.message)
            }
            if wasInterrupted {
                queue.sync {
                    for event in translator.completeTurn(promptResponse: ["stopReason": "cancelled"]) {
                        onEvent(event)
                    }
                }
                return
            }
            throw RunError.protocolFailure(method: rpc.method, message: rpc.message, stderr: stderr)
        } catch {
            let (wasStopped, stderr) = queue.sync { (stopRequested, stderrTail?.string() ?? "") }
            if wasStopped {
                throw AgentRunStopped(detail: error.localizedDescription)
            }
            throw RunError.protocolFailure(method: "session/prompt", message: error.localizedDescription, stderr: stderr)
        }
    }

    public func steer(_ prompt: AgentPrompt, id: UUID) throws {
        throw AgentSteerNotAccepted("Gemini cannot take a message mid-turn; queue it or interrupt instead")
    }

    public func interrupt() throws {
        guard let interruptTurn = liveTurnInterrupt() else {
            throw RunError.launchFailed("No active Gemini turn to interrupt")
        }
        try interruptTurn()
    }

    /// A cancel for the turn in flight, nil until agy has its prompt. Once that
    /// turn is over it writes nothing, so it can never end a later one.
    public func liveTurnInterrupt() -> (() throws -> Void)? {
        guard let turn = interruptLock.withLock({ interruptibleTurn }) else { return nil }
        return { [self] in
            // Marked just before the write, so an agy that closes on the cancel
            // reads as interrupted. A failed write takes its own mark back: agy
            // died without it, and the turn reads as an exit.
            var marked = false
            do {
                _ = try turn.transport.sendNotification(
                    method: "session/cancel", params: ["sessionId": turn.sessionId],
                    if: {
                        interruptLock.withLock {
                            guard let current = interruptibleTurn, current.id == turn.id else { return false }
                            marked = !current.cancelSent
                            interruptibleTurn?.cancelSent = true
                            return true
                        }
                    })
            } catch {
                interruptLock.withLock {
                    if marked, interruptibleTurn?.id == turn.id { interruptibleTurn?.cancelSent = false }
                }
                throw error
            }
        }
    }

    public func respond(requestID: String, decision: ApprovalDecision) throws {
        guard let activeTransport = liveTransport() else {
            throw GeminiACPTransport.TransportClosedError()
        }
        let context = queue.sync { translator.permissionContext(for: requestID) }

        // Only an option agy offered is selected; with none to match, the
        // request is cancelled rather than answered with a made-up id.
        let option: String?
        switch decision {
        case .accept: option = context?.allowOnceOptionID
        case .acceptForSession: option = context?.allowAlwaysOptionID
        case .decline: option = context?.cancelOptionID
        case .cancel: option = nil
        }
        let outcomePayload: [String: Any] = option.map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]

        try activeTransport.respondToServerRequest(requestID: requestID, result: ["outcome": outcomePayload])
        queue.sync {
            let sink = activeEventSink
            for event in translator.markPermissionResolved(requestID: requestID, decision: decision) {
                sink?(event)
            }
        }
    }

    public func stop() {
        let (existingTransport, existingChild): (GeminiACPTransport?, ProcessGroupChild?) = queue.sync {
            stopRequested = true
            let t = transport
            let c = child
            transport = nil
            child = nil
            return (t, c)
        }
        // The kill comes before `shutdown()`, which waits for the write lock: a
        // write to an agy that stopped reading holds it until agy is gone.
        if let existingChild {
            existingChild.standardOutput.readabilityHandler = nil
            existingChild.standardError.readabilityHandler = nil
            existingChild.terminateGroup(graceSeconds: ProcessGroupChild.Grace.harness)
        }
        existingTransport?.shutdown()
        if let existingChild {
            _ = ProcessGroupChild.drainRemainder(of: existingChild.standardOutput)
            _ = ProcessGroupChild.drainRemainder(of: existingChild.standardError)
        }
    }

    // MARK: - Session Startup & Handshake

    private func ensureSessionStarted(
        onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void
    ) throws -> GeminiACPTransport {
        if let existing = liveTransport(), queue.sync(execute: { activeSessionId != nil }) {
            queue.sync { activeEventSink = onEvent }
            return existing
        }
        // A stop that landed before the spawn holds: nothing is launched.
        // Like every other runner, nothing clears `stopRequested`.
        if queue.sync(execute: { stopRequested }) { throw AgentRunStopped() }

        if let workspaceMCP = config.workspaceMCP {
            do {
                try workspaceMCP.materialize()
            } catch {
                throw RunError.launchFailed("\(error)")
            }
        }

        let resolved = Self.liveResolvedCommand()
        let acpArgs = resolved.prefixArgs + GeminiCLIBackend.acpArguments(extraArgs: config.extraArgs)
        let env = Self.childEnvironment(processOwner: config.processOwner)
        let tail = GeminiStderrTail()

        let spawned: ProcessGroupChild
        do {
            spawned = try ProcessGroupChild.spawn(
                executable: resolved.executable,
                arguments: acpArgs,
                environment: env,
                currentDirectory: config.cwd,
                standardInput: .pipe
            )
        } catch {
            throw RunError.launchFailed("\(error)")
        }

        spawned.standardError.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            tail.append(chunk)
        }

        let newTransport = GeminiACPTransport(
            child: spawned,
            onIncomingLine: { [weak self] line in
                self?.handleIncomingLine(line)
            },
            onExit: { [weak self] in
                self?.handleProcessExit(spawned: spawned, tail: tail)
            }
        )

        beforeChildInstallForChecks?()
        let stoppedDuringSpawn: Bool = queue.sync {
            guard !stopRequested else { return true }
            self.child = spawned
            self.transport = newTransport
            self.stderrTail = tail
            self.activeEventSink = onEvent
            wireTranslatorCallbacksLocked()
            return false
        }
        if stoppedDuringSpawn {
            newTransport.shutdown()
            spawned.standardError.readabilityHandler = nil
            spawned.terminateGroup(graceSeconds: ProcessGroupChild.Grace.harness)
            throw AgentRunStopped()
        }

        do {
            _ = try newTransport.sendRequest(
                method: "initialize",
                params: [
                    "protocolVersion": 1,
                    "clientCapabilities": [String: Any](),
                    "clientInfo": ["name": "array", "title": "Array", "version": "0.1.0"]
                ],
                timeout: config.handshakeTimeout
            )

            let mcpServers = config.workspaceMCP?.geminiACPMCPServers ?? []
            let systemMeta = Self.systemPromptMeta(
                workspaceMCP: config.workspaceMCP, managedLeadBrief: config.managedLeadBrief,
                hostInstructions: config.hostInstructions())
            var establishedSessionId: String?
            var lostSession = false

            if let priorSessionId = config.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !priorSessionId.isEmpty {
                var params: [String: Any] = [
                    "sessionId": priorSessionId, "cwd": config.cwd.path, "mcpServers": mcpServers,
                ]
                if let systemMeta { params["_meta"] = systemMeta }
                // `session/resume` reopens without replaying history. Only agy's
                // own answers for a session it does not have move on: resume's
                // "load it with session/load" goes to load (history replay
                // suppressed), and load's -32002 "Session not found" to a fresh
                // session, like Codex's unknown-thread self-heal. Anything else,
                // a timeout included, fails the launch and the record keeps its
                // session (measured on agy 1.5.26).
                for method in ["session/resume", "session/load"] where establishedSessionId == nil {
                    let replays = method == "session/load"
                    if replays { queue.sync { translator.suppressHistoryReplay = true } }
                    defer { if replays { queue.sync { translator.suppressHistoryReplay = false } } }
                    do {
                        _ = try newTransport.sendRequest(method: method, params: params, timeout: config.handshakeTimeout)
                        establishedSessionId = priorSessionId
                    } catch let rpc as GeminiACPTransport.RPCError
                                where replays ? rpc.isSessionNotFound : (rpc.asksForLoad || rpc.isSessionNotFound) {
                        continue
                    }
                }
                lostSession = establishedSessionId == nil
            }

            if establishedSessionId == nil {
                let created = try newTransport.sendRequest(
                    method: "session/new",
                    params: ["cwd": config.cwd.path, "mcpServers": mcpServers]
                        .merging(systemMeta.map { ["_meta": $0] } ?? [:]) { $1 },
                    timeout: config.handshakeTimeout
                )
                guard let newId = (created["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !newId.isEmpty else {
                    throw RunError.protocolFailure(
                        method: "session/new",
                        message: "ACP session/new returned no sessionId",
                        stderr: tail.string()
                    )
                }
                establishedSessionId = newId
            }

            // The exact catalogue id, or the launch fails: agy rejects an unknown
            // id ("Unknown model ID"), and running its default instead would be
            // the wrong model silently.
            if let establishedSessionId, !config.model.isEmpty {
                _ = try newTransport.sendRequest(
                    method: "session/set_model",
                    params: [
                        "sessionId": establishedSessionId,
                        "modelId": config.model
                    ],
                    timeout: config.handshakeTimeout
                )
            }

            if let establishedSessionId {
                queue.sync {
                    self.activeSessionId = establishedSessionId
                    self.replacedLostSession = lostSession
                    for event in self.translator.noteSessionStarted(sessionId: establishedSessionId) {
                        onEvent(event)
                    }
                }
            }

            return newTransport
        } catch {
            let wasStopped = queue.sync { stopRequested }
            stop()
            if wasStopped {
                throw AgentRunStopped()
            }
            if let runError = error as? RunError {
                throw runError
            }
            if let rpc = error as? GeminiACPTransport.RPCError {
                throw RunError.protocolFailure(method: rpc.method, message: rpc.message, stderr: tail.string())
            }
            throw RunError.launchFailed("\(error)")
        }
    }

    private func handleIncomingLine(_ line: String) {
        queue.sync {
            let events = translator.translate(line: line)
            guard let sink = activeEventSink else { return }
            for event in events {
                sink(event)
            }
        }
    }

    private func handleProcessExit(spawned: ProcessGroupChild, tail: GeminiStderrTail) {
        // Mid-turn too: the run reports that exit itself, but the dead child is
        // still let go of and reaped, or its process lingers as a zombie.
        let (owned, notifyIdle): (Bool, (@Sendable (Int32, String?, Bool) -> Void)?) = queue.sync {
            guard self.child === spawned, !stopRequested else { return (false, nil) }
            self.transport = nil
            self.child = nil
            self.activeSessionId = nil
            return (true, inFlightTurn ? nil : idleExitHandler)
        }
        guard owned else { return }
        DispatchQueue.global(qos: .utility).async {
            let raw = spawned.wait()
            let code = (raw & 0x7F) == 0 ? (raw >> 8) & 0xFF : -1
            notifyIdle?(code, AgentFailureText.stderrTail(tail.string()), false)
        }
    }
}
#endif
