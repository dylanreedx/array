import ContinuumRevivedAgentContent
import Foundation

/// Pure configuration, catalog parsing, and side-effect-free readiness checks
/// for Gemini CLI (`@google/gemini-cli`), plus the macOS persistent ACP runner.
///
/// Compliance posture matches `ClaudeAgentRunner` and `CodexAgentRunner`: Array
/// never asks for or stores API keys — authentication belongs strictly to the
/// user's own `gemini` CLI login flow (Google OAuth).
public enum GeminiCLIBackend {
    public static let defaultApprovalMode = "yolo"
    public static let modelProbeArguments = ["--list-models", "-o", "json"]

    /// `google/<modelId>` catalogue id -> Gemini CLI `-m` / ACP `modelId` argument.
    public static func modelArgument(forCatalogId id: String) -> String {
        guard let slash = id.firstIndex(of: "/") else { return id }
        return String(id[id.index(after: slash)...])
    }

    /// Parses `gemini --list-models -o json` output into a harness catalog snapshot.
    public static func parseListModelsJSON(_ data: Data) -> AgentHarnessCatalogSnapshot? {
        guard let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
              !entries.isEmpty else { return nil }
        var models: [String] = []
        var displayNames: [String: String] = [:]
        var contextWindows: [String: Int] = [:]
        var defaultModel: String?

        for entry in entries {
            guard let rawId = ((entry["modelId"] as? String) ?? (entry["id"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawId.isEmpty else { continue }
            let qualified = rawId.contains("/") ? rawId : "google/\(rawId)"
            guard !models.contains(qualified) else { continue }
            models.append(qualified)

            if let display = ((entry["displayName"] as? String) ?? (entry["name"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !display.isEmpty {
                displayNames[qualified] = display
            }
            if let limits = entry["contextLimits"] as? [String: Any],
               let inputTokens = (limits["inputTokens"] as? Int) ?? (limits["inputTokens"] as? NSNumber)?.intValue,
               inputTokens > 0 {
                contextWindows[qualified] = inputTokens
            }
            if rawId == "auto" {
                defaultModel = qualified
            }
        }

        guard !models.isEmpty else { return nil }
        if defaultModel == nil {
            defaultModel = models.first
        }
        return AgentHarnessCatalogSnapshot(
            harness: .gemini,
            readiness: .ready,
            models: models,
            displayNames: displayNames,
            contextWindows: contextWindows,
            defaultModel: defaultModel
        )
    }

    /// Resolves Gemini CLI's `.gemini` directory (`GEMINI_CLI_HOME/.gemini` when
    /// `GEMINI_CLI_HOME` is set, otherwise `<homeDirectory>/.gemini`).
    public static func configDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    ) -> URL {
        if let override = environment["GEMINI_CLI_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            let base = URL(fileURLWithPath: expanded, isDirectory: true)
            if base.lastPathComponent == ".gemini" {
                return base
            }
            return base.appendingPathComponent(".gemini", isDirectory: true)
        }
        return homeDirectory.appendingPathComponent(".gemini", isDirectory: true)
    }

    /// Side-effect-free readiness check for Gemini CLI authentication.
    ///
    /// Gemini CLI 0.72.0 has no `auth status` subcommand: `--list-models` catches
    /// auth errors and exits 0 with static models, while `--acp` immediately pops
    /// a browser OAuth tab if `oauth-personal` is selected without stored tokens.
    /// Reading the CLI's own auth markers avoids browser popups and never touches
    /// or stores credentials.
    public static func isLoggedIn(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        fileManager: FileManager = .default
    ) -> Bool {
        func envTrue(_ key: String) -> Bool {
            environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
        }
        func envNonEmpty(_ key: String) -> Bool {
            guard let v = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            return !v.isEmpty
        }

        if envTrue("GOOGLE_GENAI_USE_GCA")
            || envTrue("GOOGLE_GENAI_USE_VERTEXAI")
            || envTrue("CLOUD_SHELL")
            || envTrue("GEMINI_CLI_USE_COMPUTE_ADC")
            || envNonEmpty("GEMINI_API_KEY") {
            return true
        }

        let geminiDir = configDirectory(environment: environment, homeDirectory: homeDirectory)
        let settingsURL = geminiDir.appendingPathComponent("settings.json")
        var selectedType: String?
        if let rawData = fileManager.contents(atPath: settingsURL.path),
           let rawText = String(data: rawData, encoding: .utf8),
           let cleanData = stripJSONComments(rawText).data(using: .utf8),
           let settings = (try? JSONSerialization.jsonObject(with: cleanData)) as? [String: Any],
           let security = settings["security"] as? [String: Any],
           let auth = security["auth"] as? [String: Any],
           let selected = auth["selectedType"] as? String {
            selectedType = selected.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        switch selectedType {
        case "vertex-ai", "cloud-shell", "compute-default-credentials":
            return true
        case "gateway":
            return envNonEmpty("GOOGLE_GEMINI_BASE_URL")
        case "gemini-api-key":
            return envNonEmpty("GEMINI_API_KEY")
        case "oauth-personal", nil, "":
            // Default OAuth token file (`~/.gemini/oauth_creds.json`).
            let oauthURL = geminiDir.appendingPathComponent("oauth_creds.json")
            if let data = fileManager.contents(atPath: oauthURL.path),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                let refresh = (obj["refresh_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let access = (obj["access_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !refresh.isEmpty || !access.isEmpty {
                    return true
                }
            }
            // Encrypted / Keychain credential mode (`GEMINI_FORCE_ENCRYPTED_FILE_STORAGE=true`
            // or future default): verify active Google account or encrypted credentials file.
            let encryptedURL = geminiDir.appendingPathComponent("gemini-credentials.json")
            if fileManager.fileExists(atPath: encryptedURL.path),
               let attrs = try? fileManager.attributesOfItem(atPath: encryptedURL.path),
               let size = attrs[.size] as? NSNumber, size.intValue > 2 {
                return true
            }
            if envTrue("GEMINI_FORCE_ENCRYPTED_FILE_STORAGE") {
                let accountsURL = geminiDir.appendingPathComponent("google_accounts.json")
                if let data = fileManager.contents(atPath: accountsURL.path),
                   let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   let active = (obj["active"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !active.isEmpty {
                    return true
                }
            }
            return false
        default:
            return false
        }
    }

    /// Quote-aware JSONC (`//` and `/* */`) comment stripper for `~/.gemini/settings.json`.
    public static func stripJSONComments(_ input: String) -> String {
        var result = ""
        result.reserveCapacity(input.count)
        var i = input.startIndex
        var inString = false
        var escaped = false

        while i < input.endIndex {
            let c = input[i]
            let nextIndex = input.index(after: i)
            if inString {
                result.append(c)
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    inString = false
                }
                i = nextIndex
                continue
            }

            if c == "\"" {
                inString = true
                result.append(c)
                i = nextIndex
                continue
            }

            if c == "/", nextIndex < input.endIndex {
                let next = input[nextIndex]
                if next == "/" {
                    i = input.index(after: nextIndex)
                    while i < input.endIndex, input[i] != "\n" {
                        i = input.index(after: i)
                    }
                    continue
                } else if next == "*" {
                    i = input.index(after: nextIndex)
                    while i < input.endIndex {
                        let after = input.index(after: i)
                        if input[i] == "*", after < input.endIndex, input[after] == "/" {
                            i = input.index(after: after)
                            break
                        }
                        i = after
                    }
                    continue
                }
            }

            result.append(c)
            i = nextIndex
        }
        return result
    }

    /// CLI arguments for launching `gemini --acp`.
    public static func acpArguments(
        model: String,
        approvalMode: String = defaultApprovalMode,
        skipTrust: Bool = true,
        extraArgs: [String] = []
    ) -> [String] {
        var args = ["--acp"]
        if skipTrust {
            args.append("--skip-trust")
        }
        if !approvalMode.isEmpty {
            args += ["--approval-mode", approvalMode]
        }
        if !model.isEmpty {
            args += ["-m", model]
        }
        args += extraArgs
        return args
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
        public var cwd: URL
        public var sessionId: String?
        public var approvalMode: String
        public var extraArgs: [String]
        public var workspaceMCP: WorkspaceMCPConfiguration?
        public var processOwner: String?
        public var handshakeTimeout: TimeInterval
        public var promptTimeout: TimeInterval

        public init(
            model: String,
            cwd: URL,
            sessionId: String? = nil,
            approvalMode: String = GeminiCLIBackend.defaultApprovalMode,
            extraArgs: [String] = [],
            workspaceMCP: WorkspaceMCPConfiguration? = nil,
            processOwner: String? = nil,
            handshakeTimeout: TimeInterval = 30,
            promptTimeout: TimeInterval = 86_400
        ) {
            self.model = model
            self.cwd = cwd
            self.sessionId = sessionId
            self.approvalMode = approvalMode
            self.extraArgs = extraArgs
            self.workspaceMCP = workspaceMCP
            self.processOwner = processOwner
            self.handshakeTimeout = handshakeTimeout
            self.promptTimeout = promptTimeout
        }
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
    private var interruptRequested = false

    private var spawnRequestHandler: (@Sendable (SpawnRequest) -> Void)?
    private var runtimeObservationHandler: (@Sendable (AgentRuntimeObservation) -> Void)?
    private var steerDispositionHandler: (@Sendable (UUID, AgentSteerDisposition) -> Void)?
    private var idleExitHandler: (@Sendable (Int32, String?, Bool) -> Void)?
    private var observedAdvertisedCommands: Set<String>?

    public init(config: Config) {
        self.config = config
        let qualified = config.model.contains("/") ? config.model : "google/\(config.model)"
        self.translator = GeminiEventTranslator(workingDirectory: config.cwd, activeModel: qualified)
    }

    // MARK: - Executable Resolution & Child Environment

    public static func resolvedCommand(
        pathDirs: [String],
        extraDirs: [String],
        fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> PiAgentRunner.ResolvedCommand {
        let detector = ToolDetector(fileExists: fileExists)
        if let found = detector.locate("gemini", in: pathDirs + extraDirs) {
            return PiAgentRunner.ResolvedCommand(executable: found, prefixArgs: [])
        }
        return PiAgentRunner.ResolvedCommand(executable: "/usr/bin/env", prefixArgs: ["gemini"])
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
        env["GEMINI_CLI_NO_RELAUNCH"] = "true"
        env["NO_COLOR"] = "1"
        env.removeValue(forKey: "GEMINI_CLI_IN_SHELL")
        env.removeValue(forKey: "GEMINI_CLI_NESTED_SESSION")
        for key in ["ARRAY_WORKSPACE_MCP_ENDPOINT", "ARRAY_WORKSPACE_AGENT_ID", "ARRAY_WORKSPACE_MCP_TOKEN_FILE"] {
            env.removeValue(forKey: key)
        }
        return env
    }

    // MARK: - Runner State & Capabilities

    public var isSessionRunning: Bool {
        queue.sync { !stopRequested && transport?.isOpen == true }
    }

    public var advertisedCommandNames: Set<String>? {
        queue.sync { observedAdvertisedCommands }
    }

    public var canRespondToRequests: Bool {
        queue.sync { !stopRequested && transport?.isOpen == true }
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
            interruptRequested = false
            inFlightTurn = true
            activeEventSink = onEvent
            for event in translator.beginTurn() {
                onEvent(event)
            }
            return id
        }

        defer {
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
                timeout: config.promptTimeout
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
            let (wasStopped, wasInterrupted, stderr) = queue.sync {
                (stopRequested, interruptRequested, stderrTail?.string() ?? "")
            }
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
            let (wasStopped, wasInterrupted, stderr) = queue.sync {
                (stopRequested, interruptRequested, stderrTail?.string() ?? "")
            }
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
        throw AgentSteerNotAccepted("Gemini CLI cancels an active prompt when steered; queue or interrupt instead")
    }

    public func interrupt() throws {
        let (activeTransport, sessionId): (GeminiACPTransport, String) = try queue.sync {
            guard let t = transport, t.isOpen, let sid = activeSessionId, inFlightTurn else {
                throw RunError.launchFailed("No active Gemini turn to interrupt")
            }
            interruptRequested = true
            return (t, sid)
        }
        try activeTransport.sendNotification(method: "session/cancel", params: ["sessionId": sessionId])
    }

    public func respond(requestID: String, decision: ApprovalDecision) throws {
        let (activeTransport, context): (GeminiACPTransport, GeminiEventTranslator.PermissionRequestContext?) = try queue.sync {
            guard !stopRequested, let t = transport, t.isOpen else {
                throw GeminiACPTransport.TransportClosedError()
            }
            return (t, translator.permissionContext(for: requestID))
        }

        let outcomePayload: [String: Any]
        switch decision {
        case .accept:
            outcomePayload = ["outcome": "selected", "optionId": context?.allowOnceOptionID ?? "proceed_once"]
        case .acceptForSession:
            outcomePayload = ["outcome": "selected", "optionId": context?.allowAlwaysOptionID ?? "proceed_always"]
        case .decline, .cancel:
            outcomePayload = ["outcome": "cancelled"]
        }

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
        existingTransport?.shutdown()
        if let existingChild {
            existingChild.standardError.readabilityHandler = nil
            existingChild.terminateGroup(graceSeconds: ProcessGroupChild.Grace.harness)
            _ = ProcessGroupChild.drainRemainder(of: existingChild.standardOutput)
            _ = ProcessGroupChild.drainRemainder(of: existingChild.standardError)
        }
    }

    // MARK: - Session Startup & Handshake

    private func ensureSessionStarted(
        onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void
    ) throws -> GeminiACPTransport {
        if let existing: GeminiACPTransport = queue.sync(execute: {
            guard !stopRequested, let t = transport, t.isOpen, activeSessionId != nil else { return nil }
            activeEventSink = onEvent
            return t
        }) {
            return existing
        }

        if let workspaceMCP = config.workspaceMCP {
            do {
                try workspaceMCP.materialize()
            } catch {
                throw RunError.launchFailed("\(error)")
            }
        }

        let resolved = Self.liveResolvedCommand()
        let acpArgs = resolved.prefixArgs + GeminiCLIBackend.acpArguments(
            model: config.model,
            approvalMode: config.approvalMode,
            skipTrust: true,
            extraArgs: config.extraArgs
        )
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

        queue.sync {
            self.stopRequested = false
            self.child = spawned
            self.transport = newTransport
            self.stderrTail = tail
            self.activeEventSink = onEvent
            wireTranslatorCallbacksLocked()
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
            var establishedSessionId: String?

            if let priorSessionId = config.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !priorSessionId.isEmpty {
                queue.sync { translator.suppressHistoryReplay = true }
                defer { queue.sync { translator.suppressHistoryReplay = false } }
                do {
                    _ = try newTransport.sendRequest(
                        method: "session/load",
                        params: [
                            "sessionId": priorSessionId,
                            "cwd": config.cwd.path,
                            "mcpServers": mcpServers
                        ],
                        timeout: config.handshakeTimeout
                    )
                    establishedSessionId = priorSessionId
                } catch let stopped as AgentRunStopped {
                    throw stopped
                } catch {
                    // Stale or missing session on disk: self-heal to a fresh `session/new`.
                    establishedSessionId = nil
                }
            }

            if establishedSessionId == nil {
                let created = try newTransport.sendRequest(
                    method: "session/new",
                    params: [
                        "cwd": config.cwd.path,
                        "mcpServers": mcpServers
                    ],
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

            if let establishedSessionId, !config.model.isEmpty {
                _ = try? newTransport.sendRequest(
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
        let notifyIdle: (@Sendable (Int32, String?, Bool) -> Void)? = queue.sync {
            guard self.child === spawned, !stopRequested, !inFlightTurn else { return nil }
            self.transport = nil
            self.child = nil
            self.activeSessionId = nil
            return idleExitHandler
        }
        guard let notifyIdle else { return }
        DispatchQueue.global(qos: .utility).async {
            let raw = spawned.wait()
            let code = (raw & 0x7F) == 0 ? (raw >> 8) & 0xFF : -1
            notifyIdle(code, AgentFailureText.stderrTail(tail.string()), false)
        }
    }
}
#endif
