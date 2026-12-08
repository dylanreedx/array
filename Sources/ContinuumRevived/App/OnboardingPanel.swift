import AppKit
import ContinuumRevivedCore
import ContinuumRevivedAgentUI

/// Go-live Phase 4: the first-run window. Shown once when the app boots on a
/// fresh profile (empty registry), and reopenable any time from
/// Help > Environment Setup… — the same panel is also where the
/// missing-command alert points, replacing the dead-end "not found on $PATH".
///
/// v1 ships welcome + environment check (live re-check) + connect-via-real-
/// tile. The claude notification-hook consent step (ticket 42) slots in here
/// once its installer/consent machinery exists — today only the consumer half
/// of that ticket is built.
@MainActor
final class OnboardingPanel {
    /// One environment probe: how to check a tool (or a provider login) and
    /// what to tell the user when it's missing. Injected so the self-check is
    /// deterministic.
    struct Probe {
        let id: String
        let title: String
        /// One-line role shown under the title.
        let detail: String
        /// Full guidance line shown when the probe fails — a copy-paste
        /// install command, or the CLI login flow for provider auth. Auth is
        /// ALWAYS the CLI's own login (OAuth), never a pasted API key.
        let missingGuidance: String
        /// Launch profile that opens a real tile so the CLI's own login/auth
        /// flow runs inside Array; nil for non-tile tools (tmux, git).
        let connectProfileId: String?
        var isOptional = false
        /// Returns a short display string when satisfied (a path, or an auth
        /// status), nil when not. May run a bounded subprocess — refresh is
        /// synchronous, so keep probes under ~a second each.
        let locate: () -> String?
        /// What the last `locate` learned about why it failed, when that is
        /// more exact than `missingGuidance`.
        var failureGuidance: () -> String? = { nil }
    }

    var onCreateZone: (() -> Void)?
    var onOpenTile: ((String) -> Void)?
    var onClose: (() -> Void)?
    var onRecheck: (() -> Void)?
    var onSkipStarter: (() -> Void)?

    private let probes: [Probe]
    private var panel: NSPanel?
    private var previousKeyWindow: NSWindow?
    private var statusLabels: [String: NSTextField] = [:]
    private var guidanceLabels: [String: NSTextField] = [:]
    private var probeRows: [String: NSView] = [:]
    private var connectButtons: [String: NSButton] = [:]

    init(probes: [Probe]) {
        self.probes = probes
    }

    /// The panel's auth probes for this launch: none in a check or QA run.
    static func appProbes(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [Probe] {
        guard LiveCheckGate.allowsLiveProviders(arguments: arguments, environment: environment) else { return [] }
        return liveProbes(environment: { ToolEnvironment.shared.environment() })
    }

    /// The real environment: claude/codex/pi through the augmented PATH
    /// (ToolEnvironment), tmux through its locator, git through the CLT
    /// presence check that does NOT trigger the Xcode CLT install dialog, and
    /// pi provider logins through `pi auth check` — auth is always the CLI's
    /// own `/login` OAuth flow, never a pasted API key.
    static func liveProbes(
        environment: @escaping () -> [String: String],
        defaults: UserDefaults = .standard
    ) -> [Probe] {
        func locateOnPath(_ name: String) -> (() -> String?) {
            {
                ToolDetector.live.locate(name, in: ToolDetector.splitPath(environment()["PATH"] ?? ""))
            }
        }
        func piAuthStatus(provider: String) -> (() -> String?) {
            {
                guard let pi = locateOnPath("pi")() else { return nil }
                guard let output = boundedOutput(
                    executable: pi,
                    arguments: ["auth", "check", "--provider", provider, "--json", "--no-refresh"],
                    environment: environment(),
                    timeout: 3.0
                ) else { return nil }
                guard output.contains("\"status\":\"ready\"") else { return nil }
                if let match = output.range(of: "\"authType\":\"([a-z-]+)\"", options: .regularExpression) {
                    let authType = output[match].split(separator: ":").last.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
                    return "signed in (\(authType ?? "CLI auth"))"
                }
                return "signed in (CLI auth)"
            }
        }
        func claudeAuthStatus() -> (() -> String?) {
            {
                guard let claude = locateOnPath("claude")() else { return nil }
                guard let output = boundedOutput(
                    executable: claude,
                    arguments: ["auth", "status", "--json"],
                    environment: environment(),
                    timeout: 3.0
                ) else { return nil }
                guard ClaudeCLIBackend.isLoggedIn(authStatusJSON: Data(output.utf8)) else { return nil }
                return "signed in (claude.ai)"
            }
        }
        func codexAuthStatus() -> (() -> String?) {
            {
                guard let codex = locateOnPath("codex")() else { return nil }
                // `codex login status` has no --json (it errors); parse the real
                // text shape. It prints that text on STDERR, so read both streams
                // (the catalog probe learned this first). `boundedOutput` returns
                // only on a clean exit (exit 0), so a non-nil value already implies
                // exit 0 — the isLoggedIn text check then confirms the sign-in.
                guard let output = boundedOutput(
                    executable: codex,
                    arguments: ["login", "status"],
                    environment: environment(),
                    timeout: 3.0,
                    includeStderr: true
                ) else { return nil }
                guard CodexCLIBackend.isLoggedIn(statusOutput: output, exitCode: 0) else { return nil }
                return "signed in (ChatGPT)"
            }
        }
        // Read the way the model catalogue reads it (`ModelsAnswer`), so only
        // agy's own signed-out answer tells the user to sign in.
        var geminiFailure: String?
        func geminiAuthStatus() -> String? {
            geminiFailure = nil
            guard let agy = locateOnPath(GeminiCLIBackend.executableName)() else {
                geminiFailure = "Install agy first, then run it in a terminal to sign in."
                return nil
            }
            switch AgentModelCatalog.geminiModelsAnswer(executable: agy, timeout: 5.0) {
            case .ready: return "signed in (Google)"
            case .signedOut: break
            case .noGeminiModels: geminiFailure = "agy answered, but this account has no Gemini models."
            case .failed: geminiFailure = "Couldn't check agy. You may be offline or signed out. Re-check, or run agy."
            }
            return nil
        }
        // At least one agent CLI must be installed for managed agents to run;
        // any one satisfies it, and all can coexist and be chosen per
        // agent via the agent composer harness control.
        func anyAgentBackendPresent() -> String? {
            for name in ["claude", "codex", GeminiCLIBackend.executableName, "pi"] where locateOnPath(name)() != nil {
                return "ready"
            }
            return nil
        }
        return [
            Probe(
                id: "agent-harness",
                title: "Agent harness (at least one required)",
                detail: "Claude Code, Codex, Gemini, and Pi are independent managed-agent harnesses. Install and sign in to each harness you select; Array never falls back to another CLI.",
                missingGuidance: "Install at least one of Claude Code, Codex, Gemini, or pi (options below) to run managed agents.",
                connectProfileId: nil,
                locate: anyAgentBackendPresent
            ),
            Probe(
                id: "claude",
                title: "Claude Code",
                detail: "Claude terminal tiles, and managed agents on Claude models.",
                missingGuidance: "Install: curl -fsSL https://claude.ai/install.sh | bash",
                connectProfileId: "claude",
                locate: locateOnPath("claude")
            ),
            Probe(
                id: "claude-auth",
                title: "Claude models (Claude Code)",
                detail: "Managed agents run Claude models through your own Claude Code sign-in — no API keys.",
                missingGuidance: "Sign in: run claude in a terminal and follow its login (OAuth — no API keys)",
                connectProfileId: nil,
                locate: claudeAuthStatus()
            ),
            Probe(
                id: "codex",
                title: "Codex",
                detail: "Managed agents run OpenAI models through your own Codex sign-in — no API keys.",
                missingGuidance: "Install: npm install -g @openai/codex",
                connectProfileId: "codex",
                locate: locateOnPath("codex")
            ),
            Probe(
                id: "codex-auth",
                title: "OpenAI models (Codex)",
                detail: "Managed agents run OpenAI models through your own Codex sign-in — no API keys.",
                missingGuidance: "Sign in: run codex in a terminal and follow its login (OAuth — no API keys)",
                connectProfileId: nil,
                locate: codexAuthStatus()
            ),
            Probe(
                id: "gemini",
                title: "Gemini",
                detail: "Managed agents run Google Gemini models through Antigravity's agy and its own sign-in — no API keys.",
                missingGuidance: "Install Antigravity's agy: curl -fsSL https://antigravity.google/cli/install.sh | bash",
                connectProfileId: "agy",
                locate: locateOnPath(GeminiCLIBackend.executableName)
            ),
            Probe(
                id: "gemini-auth",
                title: "Google models (Gemini)",
                detail: "Managed agents run Gemini models through Antigravity's agy Google sign-in — no API keys.",
                missingGuidance: "Sign in: run agy in a terminal and sign in there (Google OAuth — no API keys)",
                connectProfileId: nil,
                locate: geminiAuthStatus,
                failureGuidance: { geminiFailure }
            ),
            Probe(
                id: "pi",
                title: "Pi",
                detail: "Pi strictly owns its own authentication, configuration, extensions, model catalogue, sessions, tools, and spawn side channels.",
                missingGuidance: "Install: npm install -g @earendil-works/pi-coding-agent (needs Node — no npm? brew install node first)",
                connectProfileId: nil,
                locate: locateOnPath("pi")
            ),
            Probe(
                id: "pi-auth-anthropic",
                title: "Claude models (pi ▸ anthropic)",
                detail: "Pi-owned Anthropic provider login. Selecting Pi always runs Pi; it never switches to Claude Code.",
                missingGuidance: "Sign in: run pi in a terminal, then /login anthropic (OAuth — no API keys)",
                connectProfileId: nil,
                locate: piAuthStatus(provider: "anthropic")
            ),
            Probe(
                id: "pi-auth-openai-codex",
                title: "GPT models (pi ▸ openai-codex)",
                detail: "Lets managed agents run GPT models.",
                missingGuidance: "Sign in: run pi in a terminal, then /login openai-codex (OAuth — no API keys)",
                connectProfileId: nil,
                locate: piAuthStatus(provider: "openai-codex")
            ),
            Probe(
                id: "tmux",
                title: "Keep terminals running (optional)",
                detail: "tmux keeps Terminal sessions alive when Array quits. Opening sessions and switching views work without it.",
                missingGuidance: "Optional: brew install tmux",
                connectProfileId: nil,
                isOptional: true,
                locate: { TmuxLocator.resolve(defaults: defaults) }
            ),
            Probe(
                id: "git",
                title: "Git (Command Line Tools)",
                detail: "File tree status, diff review, and agent worktrees.",
                missingGuidance: "Install: xcode-select --install",
                connectProfileId: nil,
                locate: {
                    for candidate in [
                        "/Library/Developer/CommandLineTools/usr/bin/git",
                        "/Applications/Xcode.app/Contents/Developer/usr/bin/git"
                    ] where FileManager.default.isExecutableFile(atPath: candidate) {
                        return candidate
                    }
                    return nil
                }
            )
        ]
    }

    /// Small bounded runner for probe subprocesses (`pi auth check`). Returns
    /// stdout (and stderr, interleaved, when `includeStderr`) on clean exit
    /// within the timeout, nil otherwise.
    private static func boundedOutput(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
        includeStderr: Bool = false
    ) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = includeStderr ? stdout : FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let killer = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func show(near host: NSWindow?) {
        let panel = ensurePanel()
        previousKeyWindow = host ?? NSApp.keyWindow
        if let host, host.screen != nil {
            let hostFrame = host.frame
            let size = panel.frame.size
            let origin = NSPoint(x: hostFrame.midX - size.width / 2, y: hostFrame.midY - size.height / 2)
            panel.setFrameOrigin(origin)
        } else {
            panel.center()
        }
        refreshStatuses()
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        panel?.orderOut(nil)
        let restoreTarget = previousKeyWindow
        panel = nil
        statusLabels = [:]
        guidanceLabels = [:]
        connectButtons = [:]
        previousKeyWindow = nil
        restoreTarget?.makeKeyAndOrderFront(nil)
        onClose?()
    }

    // MARK: - Panel construction

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 600),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.appearance = NSApp?.effectiveAppearance
        panel.title = "Welcome to Array"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false

        let root = OnboardingContentView(frame: panel.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 620, height: 600))
        root.autoresizingMask = [.width, .height]
        root.setAccessibilityIdentifier("onboarding-panel-root")
        root.wantsLayer = true
        root.applyTokens()
        panel.contentView = root

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = document
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor)
        ])

        let intro = NSTextField(wrappingLabelWithString:
            "A workspace is your desk. Zones are areas on it, each working in a project. Run Claude, Codex or Pi side by side, with your tools nearby.")
        intro.font = NSFont.systemFont(ofSize: 13)
        stack.addArrangedSubview(intro)
        intro.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36).isActive = true

        let envHeader = NSTextField(labelWithString: "Environment setup")
        envHeader.font = NSFont.boldSystemFont(ofSize: 13)
        stack.addArrangedSubview(envHeader)

        for probe in probes {
            let row = NSStackView()
            row.orientation = .vertical
            row.alignment = .leading
            row.spacing = 2

            let headline = NSStackView()
            headline.orientation = .horizontal
            headline.spacing = 6
            let status = NSTextField(labelWithString: "…")
            status.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
            statusLabels[probe.id] = status
            let title = NSTextField(labelWithString: probe.title)
            title.font = NSFont.boldSystemFont(ofSize: 12)
            headline.addArrangedSubview(status)
            headline.addArrangedSubview(title)
            if let profileId = probe.connectProfileId {
                let connect = NSButton(title: "Open a \(probe.title) tile", target: self, action: #selector(connectPressed(_:)))
                connect.identifier = NSUserInterfaceItemIdentifier(profileId)
                connect.bezelStyle = .rounded
                connect.controlSize = .small
                connectButtons[probe.id] = connect
                headline.addArrangedSubview(connect)
            }
            row.addArrangedSubview(headline)

            let detail = NSTextField(wrappingLabelWithString: probe.detail)
            detail.font = NSFont.systemFont(ofSize: 11)
            detail.textColor = .secondaryLabelColor
            row.addArrangedSubview(detail)

            let guidance = NSTextField(labelWithString: "")
            guidance.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            guidance.isSelectable = true
            guidanceLabels[probe.id] = guidance
            row.addArrangedSubview(guidance)

            probeRows[probe.id] = row
            stack.addArrangedSubview(row)
        }

        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.spacing = 10
        let recheck = NSButton(title: "Re-check", target: self, action: #selector(recheckPressed(_:)))
        recheck.bezelStyle = .rounded
        let skipStarter = NSButton(title: "Skip Starter Layout", target: self, action: #selector(skipStarterPressed(_:)))
        skipStarter.bezelStyle = .rounded
        let start = NSButton(title: "Make your first zone…", target: self, action: #selector(createZonePressed(_:)))
        start.bezelStyle = .rounded
        let done = NSButton(title: "Explore the canvas", target: self, action: #selector(donePressed(_:)))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        footer.addArrangedSubview(recheck)
        footer.addArrangedSubview(skipStarter)
        footer.addArrangedSubview(start)
        footer.addArrangedSubview(done)
        stack.addArrangedSubview(footer)

        self.panel = panel
        return panel
    }

    private func refreshStatuses() {
        // The Re-check moment is exactly when a provider login just happened
        // — re-probe the model catalogue too (throttled; inert in QA).
        AgentModelCatalog.shared.requestRefresh()
        let locations = Dictionary(uniqueKeysWithValues: probes.compactMap { probe in probe.locate().map { (probe.id, $0) } })
        let ids = Set(probes.map(\.id))
        for probe in probes {
            let located = locations[probe.id]
            let authID = "\(probe.id)-auth"
            let needsSignIn = located != nil && ids.contains(authID) && locations[authID] == nil
            probeRows[probe.id]?.isHidden = located != nil && !needsSignIn
            guard let status = statusLabels[probe.id], let guidance = guidanceLabels[probe.id] else { continue }
            if let located {
                status.stringValue = "✓"
                status.textColor = .systemGreen
                guidance.stringValue = located
                guidance.textColor = .secondaryLabelColor
            } else {
                status.stringValue = probe.isOptional ? "○" : "✗"
                status.textColor = probe.isOptional ? .secondaryLabelColor : .systemOrange
                guidance.stringValue = probe.failureGuidance() ?? probe.missingGuidance
                guidance.textColor = .labelColor
            }
            connectButtons[probe.id]?.isEnabled = located != nil
        }
    }

    @objc private func recheckPressed(_ sender: Any?) {
        refreshStatuses()
        onRecheck?()
    }

    @objc private func connectPressed(_ sender: NSButton) {
        guard let profileId = sender.identifier?.rawValue else { return }
        onOpenTile?(profileId)
    }

    @objc private func skipStarterPressed(_ sender: Any?) {
        onSkipStarter?()
    }

    @objc private func createZonePressed(_ sender: Any?) {
        close()
        onCreateZone?()
    }

    @objc private func donePressed(_ sender: Any?) {
        close()
    }

    private final class FlippedDocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    // MARK: - QA accessors (`--onboarding-panel-check`)

    var contentViewForQA: NSView? { panel?.contentView }
    var panelWindowNumberForQA: Int? { panel?.windowNumber }
    func statusTextForQA(_ id: String) -> String? { statusLabels[id]?.stringValue }
    func guidanceTextForQA(_ id: String) -> String? { guidanceLabels[id]?.stringValue }
    func connectButtonForQA(_ id: String) -> NSButton? { connectButtons[id] }
    func rowVisibleForQA(_ id: String) -> Bool { probeRows[id]?.isHiddenOrHasHiddenAncestor == false }
    func recheckForQA() { refreshStatuses() }

    enum SelfCheckError: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            if case let .message(text) = self { return text }
            return "onboarding self-check failed"
        }
    }

    /// `codex login status` prints its verdict on STDERR. The live codex-auth
    /// probe runs against a fake codex that does exactly that, so a probe that
    /// reads stdout alone reports a signed-in user as signed out.
    private static func runCodexAuthProbeSelfCheck() throws {
        let fm = FileManager.default
        let bin = fm.temporaryDirectory.appendingPathComponent("array-onboarding-codex-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: bin) }
        let codex = bin.appendingPathComponent("codex")
        func installFake(stderrLine: String, exitCode: Int) throws {
            try "#!/bin/sh\nif [ \"$1\" = login ] && [ \"$2\" = status ]; then echo '\(stderrLine)' >&2; exit \(exitCode); fi\nexit 2\n"
                .write(to: codex, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
        }
        let probes = liveProbes(environment: { ["PATH": bin.path] })
        guard let codexAuth = probes.first(where: { $0.id == "codex-auth" }) else {
            throw SelfCheckError.message("live probes lost the codex-auth row")
        }
        try installFake(stderrLine: "Logged in using ChatGPT", exitCode: 0)
        let signedIn = codexAuth.locate()
        guard signedIn == "signed in (ChatGPT)" else {
            throw SelfCheckError.message("codex prints its login status on stderr; onboarding read it as \(signedIn ?? "signed out")")
        }
        try installFake(stderrLine: "Not logged in", exitCode: 1)
        guard codexAuth.locate() == nil else {
            throw SelfCheckError.message("a signed-out codex must read as signed out")
        }
    }

    /// Deterministic witness: found/missing rows render status + guidance, a
    /// re-check picks up a tool that appeared, connect buttons follow found
    /// state and deliver their profile id, the render isn't blank, and the
    /// panel doesn't leak its window.
    static func runSelfCheck() throws {
        try runCodexAuthProbeSelfCheck()
        try runGeminiAuthRowSelfCheck()
        try AppDelegate.runClaudeSessionOnboardingSelfCheck()
        final class MutableLocation: @unchecked Sendable {
            var path: String?
            init(_ path: String?) { self.path = path }
        }
        let claudeLocation = MutableLocation("/qa/bin/claude")
        let claudeAuthLocation = MutableLocation(nil)
        let codexLocation = MutableLocation(nil)
        let authLocation = MutableLocation(nil)
        let probes = [
            Probe(id: "claude", title: "Claude Code", detail: "agent", missingGuidance: "Install: install-claude",
                  connectProfileId: "claude", locate: { claudeLocation.path }),
            Probe(id: "claude-auth", title: "Claude sign-in", detail: "auth", missingGuidance: "Run claude to sign in", connectProfileId: nil, locate: { claudeAuthLocation.path }),
            Probe(id: "codex", title: "Codex", detail: "agent", missingGuidance: "Install: install-codex",
                  connectProfileId: "codex", locate: { codexLocation.path }),
            Probe(id: "pi-auth", title: "Claude models (pi ▸ anthropic)", detail: "auth",
                  missingGuidance: "Sign in: /login anthropic", connectProfileId: nil,
                  locate: { authLocation.path }),
            Probe(id: "tmux", title: "tmux", detail: "persistence", missingGuidance: "Optional: brew install tmux",
                  connectProfileId: nil, isOptional: true, locate: { nil })
        ]
        let panel = OnboardingPanel(probes: probes)
        var opened: [String] = []
        panel.onOpenTile = { opened.append($0) }
        panel.show(near: nil)

        guard panel.statusTextForQA("claude") == "✓", panel.guidanceTextForQA("claude") == "/qa/bin/claude" else {
            throw SelfCheckError.message("claude row should show found + path, got \(panel.statusTextForQA("claude") ?? "nil") / \(panel.guidanceTextForQA("claude") ?? "nil")")
        }
        guard panel.statusTextForQA("codex") == "✗", panel.guidanceTextForQA("codex") == "Install: install-codex" else {
            throw SelfCheckError.message("codex row should show missing + guidance")
        }
        guard panel.statusTextForQA("pi-auth") == "✗", panel.guidanceTextForQA("pi-auth") == "Sign in: /login anthropic" else {
            throw SelfCheckError.message("auth row should show missing + CLI login guidance")
        }
        guard panel.connectButtonForQA("claude")?.isEnabled == true else {
            throw SelfCheckError.message("claude connect button should be enabled when found")
        }
        guard panel.connectButtonForQA("codex")?.isEnabled == false else {
            throw SelfCheckError.message("codex connect button should be disabled when missing")
        }
        guard panel.statusTextForQA("tmux") == "○" else {
            throw SelfCheckError.message("missing optional tmux must appear as a suggestion, not a failed requirement")
        }
        guard panel.connectButtonForQA("tmux") == nil else {
            throw SelfCheckError.message("tmux must not offer a connect tile")
        }

        guard panel.rowVisibleForQA("claude"), panel.connectButtonForQA("claude")?.isHiddenOrHasHiddenAncestor == false else {
            throw SelfCheckError.message("installed but signed-out Claude must retain a visible enabled CLI sign-in route")
        }

        // Live re-check: codex "gets installed" and the provider "gets signed
        // in" (CLI auth); one click updates both rows.
        codexLocation.path = "/qa/bin/codex"
        authLocation.path = "signed in (oauth)"
        panel.recheckForQA()
        guard panel.statusTextForQA("codex") == "✓", panel.guidanceTextForQA("codex") == "/qa/bin/codex",
              panel.connectButtonForQA("codex")?.isEnabled == true else {
            throw SelfCheckError.message("re-check should pick up newly installed codex")
        }
        guard panel.statusTextForQA("pi-auth") == "✓", panel.guidanceTextForQA("pi-auth") == "signed in (oauth)" else {
            throw SelfCheckError.message("re-check should pick up fresh provider auth")
        }

        panel.connectButtonForQA("claude")?.performClick(nil)
        guard opened == ["claude"] else {
            throw SelfCheckError.message("connect click should deliver the profile id, got \(opened)")
        }

        guard let content = panel.contentViewForQA,
              let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
            throw SelfCheckError.message("no content view to render")
        }
        content.cacheDisplay(in: content.bounds, to: rep)
        let metrics = VisualSnapshot.metrics(of: rep)
        guard !metrics.isBlank else {
            throw SelfCheckError.message("onboarding panel rendered blank (\(metrics.distinctSampledColors) colors)")
        }

        // Artifact so the rendered panel is reviewable (SettingsPanel precedent).
        let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let artifactDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("qa-runs/\(timestamp)/onboarding-panel", isDirectory: true)
        try? FileManager.default.createDirectory(at: artifactDir, withIntermediateDirectories: true)
        try? rep.representation(using: .png, properties: [:])?.write(to: artifactDir.appendingPathComponent("panel.png"))

        claudeAuthLocation.path = "signed in"
        panel.recheckForQA()
        guard !panel.rowVisibleForQA("claude"), !panel.rowVisibleForQA("claude-auth") else {
            throw SelfCheckError.message("fully satisfied binary and auth rows must disappear from problems-only setup")
        }

        let windowNumber = panel.panelWindowNumberForQA
        panel.close()
        if let windowNumber, NSApp.windows.contains(where: { $0.windowNumber == windowNumber && $0.isVisible }) {
            throw SelfCheckError.message("onboarding panel window leaked after close")
        }

        // The real fresh-setup rows describe three strict, independent harnesses.
        // Construction does not invoke locators, so this remains deterministic
        // and independent of what is installed on the QA host.
        let live = OnboardingPanel.liveProbes(environment: { [:] })
        let ids = live.map(\.id)
        for required in ["agent-harness", "claude", "codex", "pi"] where !ids.contains(required) {
            throw SelfCheckError.message("liveProbes is missing the \(required) row — the three harnesses + the required-one summary must all appear in fresh setup")
        }
        guard let harnessIdx = ids.firstIndex(of: "agent-harness"),
              let claudeIdx = ids.firstIndex(of: "claude"),
              let codexIdx = ids.firstIndex(of: "codex"),
              let piIdx = ids.firstIndex(of: "pi"),
              harnessIdx < claudeIdx, harnessIdx < codexIdx, harnessIdx < piIdx else {
            throw SelfCheckError.message("the 'at least one required' summary must lead the claude/codex/pi options")
        }
        let harnessTitle = live[harnessIdx].title.lowercased()
        guard harnessTitle.contains("harness"), harnessTitle.contains("required") else {
            throw SelfCheckError.message("the agent-harness row must be titled 'harness' and state one is required, got \(live[harnessIdx].title)")
        }
        let piDetail = live[piIdx].detail.lowercased()
        guard piDetail.contains("strictly owns"), piDetail.contains("spawn side channels"),
              !piDetail.contains("fallback"), !piDetail.contains("luxury") else {
            throw SelfCheckError.message("the pi row must describe strict independent ownership, got \(live[piIdx].detail)")
        }
    }
}

/// Shared token-themed native welcome surface, also rendered by appearance QA.
final class OnboardingContentView: NSView, TokenThemed {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        applyTokens()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    func applyTokens() { layer?.backgroundColor = SurfaceToken.panel.color.cgColor(in: self) }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }
}
