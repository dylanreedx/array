import ContinuumRevivedCore
import Foundation

/// TR-04 — the harness's own command list actually reaches the classifier.
///
/// `AgentSessionCommandCapabilities.advertisedNames` documented itself as coming
/// from claude's `slash_commands` on `system/init`, and
/// `AgentCommandExecutionPlanner` had a branch that refuses anything outside it.
/// Nothing in the app had ever read the key. The list was nil in every code path
/// that has ever run, the refusal branch was unreachable, and all 34 baseline
/// claude commands — including the ones that only mean anything inside claude's
/// own TUI — were serialized and sent as ordinary prompts.
///
/// This drives the REAL translator over a real init line, not a hand-built
/// capability struct: the planner's own checks were green throughout the whole
/// period the plumbing did not exist.
func runAgentCommandDiscoveryChecks() throws {
    struct CheckError: Error, CustomStringConvertible { let description: String }
    func fail(_ message: String) -> CheckError {
        CheckError(description: "command discovery: \(message)")
    }

    // MARK: 1 · claude publishes its commands on system/init and Array keeps them

    final class ObservationSink: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [AgentRuntimeObservation] = []
        func append(_ observation: AgentRuntimeObservation) {
            lock.lock(); values.append(observation); lock.unlock()
        }
        var observations: [AgentRuntimeObservation] { lock.lock(); defer { lock.unlock() }; return values }
    }

    let sink = ObservationSink()
    var translator = ClaudeEventTranslator(workingDirectory: URL(fileURLWithPath: "/tmp"))
    translator.onRuntimeObservation = { sink.append($0) }
    let initLine = """
    {"type":"system","subtype":"init","session_id":"tr04-session","model":"claude-opus-5",\
    "cwd":"/tmp","slash_commands":["compact","context","some-plugin:review","  "]}
    """
    _ = translator.translate(line: initLine)
    let observations = sink.observations
    let advertised = observations.compactMap { observation -> [String]? in
        guard case let .advertisedCommands(names) = observation else { return nil }
        return names
    }
    guard let names = advertised.first else {
        throw fail("system/init carried slash_commands and no advertisedCommands observation was emitted")
    }
    guard names == ["compact", "context", "some-plugin:review"] else {
        throw fail("advertised names were not carried verbatim minus blanks, got \(names)")
    }
    // Same line, and the facts that already worked must still work — an init
    // parser is easy to break by adding to it.
    guard observations.contains(.providerSessionId("tr04-session")),
          observations.contains(.resolvedModel("anthropic/claude-opus-5")) else {
        throw fail("adding slash_commands broke session-id or resolved-model capture")
    }

    // An init WITHOUT the key must leave the list undiscovered, not empty: nil
    // means "answer from the baseline catalogue" and an empty set means "this
    // session has no commands", and confusing the two disables everything.
    var quiet = ClaudeEventTranslator(workingDirectory: URL(fileURLWithPath: "/tmp"))
    let quietSink = ObservationSink()
    quiet.onRuntimeObservation = { quietSink.append($0) }
    _ = quiet.translate(line: """
    {"type":"system","subtype":"init","session_id":"tr04-quiet","cwd":"/tmp"}
    """)
    guard !quietSink.observations.contains(where: {
        if case .advertisedCommands = $0 { return true }
        return false
    }) else {
        throw fail("an init with no slash_commands key must not report a discovered list")
    }

    // MARK: 2 · the narrowing that list unlocks

    var capabilities = AgentSessionCommandCapabilities.claudeOneShot
    capabilities.advertisedNames = Set(names)
    let known = AgentCommandDescriptor(
        id: "check.context", name: "context", sourceIdentifier: "discovery-check", surface: .providerSlash)
    let unknown = AgentCommandDescriptor(
        id: "check.hooks", name: "hooks", sourceIdentifier: "discovery-check", surface: .providerSlash)
    guard AgentCommandExecutionPlanner.resolve(known, capabilities: capabilities) == .harnessDelegated else {
        throw fail("an advertised command must stay delegated")
    }
    if case .unavailable = AgentCommandExecutionPlanner.resolve(unknown, capabilities: capabilities) {} else {
        throw fail("a command claude did not advertise must be disabled once the list exists")
    }
    // And with no list at all it stays delegated — refusing on a missing list
    // would disable every command until the first turn had run.
    guard AgentCommandExecutionPlanner.resolve(unknown, capabilities: .claudeOneShot) == .harnessDelegated else {
        throw fail("before discovery the baseline catalogue must answer")
    }

    // MARK: 3 · Legacy and missing Pi command responses

    // Keep the baseline catalogue when a response supplies no usable entries.
    for unrecognised: [String: Any] in [
        [:],
        ["something": "else"],
        ["commands": []],
        ["commands": [[:] as [String: Any]]],
        ["result": ["commands": []]],
        ["data": ["commands": []]],
    ] {
        guard PiRpcAgentRunner.parseAdvertisedCommands(unrecognised) == nil,
              PiRpcAgentRunner.parseCommandSourcePaths(unrecognised) == nil else {
            throw fail("an unrecognised or empty get_commands response must leave discovery undone, not empty")
        }
    }
    for recognised: [String: Any] in [
        ["commands": ["compact", "fork"]],
        ["result": ["commands": ["compact", "fork"]]],
        ["result": ["compact", "fork"]],
        ["commands": [["name": "compact"], ["command": "fork"]]],
    ] {
        guard PiRpcAgentRunner.parseAdvertisedCommands(recognised) == ["compact", "fork"] else {
            throw fail("a recognised get_commands response was not parsed, got \(String(describing: PiRpcAgentRunner.parseAdvertisedCommands(recognised)))")
        }
    }

    print("Agent command discovery checks passed: Claude init preserved session id and model; Claude and Pi command lists narrowed discovery; missing lists preserved the baseline")
}

func runSlashCommandDataChecks() async throws {
    struct Failure: Error { let message: String }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let checkout = root.appendingPathComponent("checkout")
    for folder in [".claude/commands", "checkout/.claude/commands", "checkout/.claude/skills/collision"] {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
    }
    try "---\nname: collision\n---\nfirst".write(to: root.appendingPathComponent(".claude/commands/collision.md"), atomically: true, encoding: .utf8)
    try "---\nname: collision\n---\nsecond".write(to: checkout.appendingPathComponent(".claude/skills/collision/SKILL.md"), atomically: true, encoding: .utf8)
    try "---\nname: collision\n---\nthird".write(to: checkout.appendingPathComponent(".claude/commands/collision.md"), atomically: true, encoding: .utf8)
    var capabilityFailures = 0
    for backend in AgentHarness.allCases {
        for capabilities in [AgentSessionCommandCapabilities.oneShotProse,
            AgentSessionCommandCapabilities(interpretsLeadingSlash: true, canDelegateCommands: false, advertisedNames: [])] {
            let scoped = AgentCompletionContext(agentID: AgentID(rawValue: UUID()), backend: backend,
                checkoutRoot: checkout, arrayProjectRoot: root, trustState: .trusted, commandCapabilities: capabilities)
            let rows = await AgentCommandCompletionProvider().suggestions(for: AgentCompletionQuery(
                trigger: "/", text: "", replacementRange: NSRange(location: 0, length: 0), context: scoped))
            let candidates = rows.filter { $0.provenance.backend == backend && $0.provenance.scope == .system && $0.title != "compact" }
            if !candidates.isEmpty { capabilityFailures += 1; print("Capability mismatch: unavailable provider rows remain visible for \(backend)") }

        }
    }
    let context = AgentCompletionContext(agentID: AgentID(rawValue: UUID()), backend: .claudeCode,
        checkoutRoot: checkout, arrayProjectRoot: root, trustState: .trusted, commandCapabilities: .claudeOneShot)
    let registry = AgentCompletionProviderRegistry(providers: [AgentCommandCompletionProvider()])
    let rows = await registry.suggestions(for: AgentCompletionQuery(trigger: "/", text: "collision", replacementRange: NSRange(location: 0, length: 0), context: context))
    let picked = rows.filter { $0.title == "collision" }
    guard picked.count == 1, FileManager.default.contentsEqual(atPath: picked[0].provenance.sourceIdentifier, andPath: checkout.appendingPathComponent(".claude/skills/collision/SKILL.md").path) else {
        throw Failure(message: "unaddressable Claude duplicates must collapse to the winning skill source: \(picked.map(\.provenance.sourceIdentifier))")
    }
    for row in picked {
        guard case let .command(invocation) = row.payload,
              let descriptor = AgentCommandCatalog.resolve(descriptorID: invocation.descriptorID, context: context),
              descriptor.sourceIdentifier == row.provenance.sourceIdentifier,
              AgentCommandExecutionPlanner.resolve(descriptor, capabilities: .claudeOneShot) == .skillTemplate else {
            throw Failure(message: "selected source did not resolve to its executable descriptor")
        }
    }
    for folder in [".pi/skills/collision", ".pi/prompts"] {
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent(folder), withIntermediateDirectories: true)
    }
    try "---\nname: collision\ndescription: skill witness\n---\nskill".write(
        to: checkout.appendingPathComponent(".pi/skills/collision/SKILL.md"), atomically: true, encoding: .utf8)
    try "---\ndescription: prompt witness\n---\nprompt".write(
        to: checkout.appendingPathComponent(".pi/prompts/collision.md"), atomically: true, encoding: .utf8)
    let piContext = AgentCompletionContext(agentID: AgentID(rawValue: UUID()), backend: .pi,
        checkoutRoot: checkout, arrayProjectRoot: root, trustState: .trusted,
        commandCapabilities: .init(interpretsLeadingSlash: false, canDelegateCommands: true))
    let piRows = await registry.suggestions(for: .init(trigger: "/", text: "collision",
        replacementRange: NSRange(location: 0, length: 0), context: piContext))
    let piCommands = piRows.filter { $0.provenance.backend == .pi }.compactMap { row -> String? in
        guard case let .command(invocation) = row.payload,
              let descriptor = AgentCommandCatalog.resolve(descriptorID: invocation.descriptorID, context: piContext),
              descriptor.sourceIdentifier == row.provenance.sourceIdentifier else { return nil }
        return invocation.nativeSlashText
    }
    guard Set(piCommands) == ["/collision", "/skill:collision"] else {
        throw Failure(message: "Pi prompt and skill must retain their distinct native namespaces: \(piCommands)")
    }
    // Presentation may use a common short label while payloads remain native.
    // Feed real catalogue/provider rows through that registry boundary and prove
    // display text cannot discard a selected command's identity.
    let shortLabels = piRows.filter { $0.provenance.backend == .pi }.map { row in
        AgentCompletion(id: row.id, title: "collision", insertionText: "/collision",
            payload: row.payload, provenance: row.provenance, isEnabled: row.isEnabled)
    }
    let shortLabelRegistry = AgentCompletionProviderRegistry(providers: [StaticAgentCompletionProvider(
        providerID: "check.short-labels", trigger: "/", completions: shortLabels)])
    let retained = await shortLabelRegistry.suggestions(for: .init(trigger: "/", text: "collision",
        replacementRange: NSRange(location: 0, length: 0), context: piContext))
    guard retained.count == 2, Set(retained.map(\.id)).count == 2 else {
        throw Failure(message: "same display insertion discarded a distinct command source")
    }
    for row in retained {
        guard case let .command(invocation) = row.payload,
              let descriptor = AgentCommandCatalog.resolve(descriptorID: invocation.descriptorID, context: piContext),
              descriptor.sourceIdentifier == row.provenance.sourceIdentifier,
              AgentCommandExecutionPlanner.resolve(descriptor, capabilities: piContext.commandCapabilities) == .skillTemplate else {
            throw Failure(message: "short-label acceptance resolved the wrong source or execution plan")
        }
    }
    let skillURL = checkout.appendingPathComponent(".pi/skills/collision/SKILL.md")
    let skillPath = skillURL.resolvingSymlinksInPath().standardizedFileURL.path
    // Pi's RPC mode wraps RpcSlashCommand entries in data.commands. The
    // transport delivers the entire response frame to the runner's parsers.
    let piResponseEntries: [[String: Any]] = [
        ["name": "skill:collision", "source": "skill", "sourceInfo": [
            "path": skillURL.path, "source": "local", "scope": "project", "origin": "top-level",
        ]],
        ["name": "mcp", "source": "extension", "sourceInfo": [
            "path": "builtin:mcp", "source": "builtin", "scope": "user", "origin": "top-level",
        ]],
    ]
    let piResponse: [String: Any] = [
        "id": "rpc-2", "type": "response", "command": "get_commands", "success": true,
        "data": ["commands": piResponseEntries],
    ]
    guard PiRpcAgentRunner.parseAdvertisedCommands(piResponse) == ["skill:collision", "mcp"],
          PiRpcAgentRunner.parseCommandSourcePaths(piResponse) == ["skill:collision": skillPath, "mcp": "builtin:mcp"] else {
        throw Failure(message: "Pi command names or source identities were lost in the RPC data envelope")
    }
    for plugin in ["first", "second"] {
        let directory = checkout.appendingPathComponent(".claude/plugins/\(plugin)")
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("skills/collision"), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["name": plugin]).write(to: directory.appendingPathComponent(".claude-plugin/plugin.json"))
        try "---\nname: collision\ndescription: plugin witness\n---\nplugin".write(
            to: directory.appendingPathComponent("skills/collision/SKILL.md"), atomically: true, encoding: .utf8)
    }
    let pluginRows = await registry.suggestions(for: .init(trigger: "/", text: "collision",
        replacementRange: NSRange(location: 0, length: 0), context: context))
    let pluginNames = pluginRows.filter { $0.provenance.scope == .plugin }.compactMap { row -> String? in
        guard case let .command(invocation) = row.payload else { return nil }
        return invocation.nativeSlashText
    }
    guard Set(pluginNames) == ["/first:collision", "/second:collision"] else {
        throw Failure(message: "Claude plugin manifest namespaces lost: \(pluginNames); discovered \(AgentCommandResourceDiscovery.discover(context: context).filter { $0.sourceIdentifier.contains("plugins") })")
    }
    let alternate = root.appendingPathComponent(".pi/prompts/collision.md")
    try FileManager.default.createDirectory(at: alternate.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "---\ndescription: configured source witness\n---\nalternate".write(to: alternate, atomically: true, encoding: .utf8)
    let unresolved = await registry.suggestions(for: .init(trigger: "/", text: "collision",
        replacementRange: NSRange(location: 0, length: 0), context: piContext))
    guard !unresolved.contains(where: { row in
        guard case let .command(invocation) = row.payload else { return false }
        return invocation.harness == .pi && invocation.name == "collision"
    }) else { throw Failure(message: "ambiguous Pi source winner must wait for CLI evidence") }
    let authoritative = AgentCompletionContext(agentID: piContext.agentID, backend: .pi,
        checkoutRoot: checkout, arrayProjectRoot: root, trustState: .trusted,
        commandCapabilities: .init(interpretsLeadingSlash: false, canDelegateCommands: true,
            advertisedNames: ["collision", "skill:collision"], commandSourcePaths:
                PiRpcAgentRunner.parseCommandSourcePaths(["commands": [["name": "collision", "sourceInfo": ["path": alternate.path]]]])))
    let authoritativeRows = await registry.suggestions(for: .init(trigger: "/", text: "collision",
        replacementRange: NSRange(location: 0, length: 0), context: authoritative))
    let winningRows = authoritativeRows.filter { $0.title == "collision" }
    guard winningRows.count == 1,
          FileManager.default.contentsEqual(atPath: winningRows[0].provenance.sourceIdentifier, andPath: alternate.path) else {
        throw Failure(message: "live CLI source selection must outrank inferred resource precedence: \(winningRows.map(\.provenance.sourceIdentifier)); expected \(alternate.path)")
    }
    let rootSkill = root.appendingPathComponent(".claude/skills/collision/SKILL.md")
    try FileManager.default.createDirectory(at: rootSkill.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "---\nname: collision\ndescription: root skill\n---\nroot skill".write(to: rootSkill, atomically: true, encoding: .utf8)
    let nested = AgentCompletionContext(agentID: context.agentID, backend: .claudeCode,
        checkoutRoot: checkout, arrayProjectRoot: root, trustState: .trusted,
        commandCapabilities: .init(interpretsLeadingSlash: true, canDelegateCommands: false,
            advertisedNames: ["collision", "checkout:collision"]))
    let nestedRows = await registry.suggestions(for: .init(trigger: "/", text: "collision",
        replacementRange: NSRange(location: 0, length: 0), context: nested))
    guard Set(nestedRows.map(\.insertionText)) == ["/collision", "/checkout:collision"] else {
        throw Failure(message: "advertised nested Claude namespace lost: \(nestedRows.map(\.insertionText))")
    }
    guard let shadowed = AgentCommandCatalog.baseline(for: .claudeCode).first(where: { $0.surface == .providerSlash && $0.name != "compact" }) else {
        throw Failure(message: "missing provider baseline fixture")
    }
    let shadowSource = checkout.appendingPathComponent(".claude/skills/\(shadowed.name)/SKILL.md")
    try FileManager.default.createDirectory(at: shadowSource.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "---\nname: \(shadowed.name)\ndescription: shadow witness\n---\nshadow".write(to: shadowSource, atomically: true, encoding: .utf8)
    let shadowRows = await registry.suggestions(for: .init(trigger: "/", text: shadowed.name,
        replacementRange: NSRange(location: 0, length: 0), context: context))
    guard !shadowRows.contains(where: { $0.id == shadowed.id }),
          shadowRows.contains(where: { FileManager.default.contentsEqual(atPath: $0.provenance.sourceIdentifier, andPath: shadowSource.path) }) else {
        throw Failure(message: "source-shadowed baseline must not remain a second selectable row")
    }
    guard let piNative = AgentCommandCatalog.baseline(for: .pi).first(where: { $0.surface == .providerSlash && $0.name != "compact" }) else {
        throw Failure(message: "missing Pi native baseline fixture")
    }
    let untrusted = checkout.appendingPathComponent(".pi/extensions/\(piNative.name).ts")
    try FileManager.default.createDirectory(at: untrusted.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "export {}".write(to: untrusted, atomically: true, encoding: .utf8)
    let trustedRows = await registry.suggestions(for: .init(trigger: "/", text: piNative.name,
        replacementRange: NSRange(location: 0, length: 0), context: piContext))
    guard trustedRows.contains(where: { $0.id == piNative.id }) else {
        throw Failure(message: "an unavailable resource must not shadow an executable native command")
    }
    let shared = checkout.appendingPathComponent(".agents/skills/collision/SKILL.md")
    try FileManager.default.createDirectory(at: shared.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "---\nname: collision\ndescription: shared skill\n---\nshared".write(to: shared, atomically: true, encoding: .utf8)
    let sharedContext = AgentCompletionContext(agentID: piContext.agentID, backend: .pi,
        checkoutRoot: checkout, arrayProjectRoot: root, trustState: .trusted,
        commandCapabilities: .init(interpretsLeadingSlash: false, canDelegateCommands: true,
            advertisedNames: ["skill:collision"], commandSourcePaths:
                PiRpcAgentRunner.parseCommandSourcePaths(["commands": [["name": "skill:collision", "sourceInfo": ["path": shared.path]]]])))
    let sharedRows = await registry.suggestions(for: .init(trigger: "/", text: "collision",
        replacementRange: NSRange(location: 0, length: 0), context: sharedContext))
    guard sharedRows.count == 1,
          FileManager.default.contentsEqual(atPath: sharedRows[0].provenance.sourceIdentifier, andPath: shared.path) else {
        throw Failure(message: "CLI-owned shared skill must replace same-name provider resources")
    }
    var ownershipFailures: [String] = []
    let virtualSource = checkout.appendingPathComponent(".pi/prompts/virtual-source.md")
    try "---\ndescription: virtual source witness\n---\nlocal file".write(to: virtualSource, atomically: true, encoding: .utf8)
    let virtualContext = AgentCompletionContext(agentID: piContext.agentID, backend: .pi,
        checkoutRoot: checkout, arrayProjectRoot: root, trustState: .trusted,
        commandCapabilities: .init(interpretsLeadingSlash: false, canDelegateCommands: true,
            advertisedNames: ["virtual-source"], commandSourcePaths:
                PiRpcAgentRunner.parseCommandSourcePaths(["commands": [["name": "virtual-source", "sourceInfo": ["path": "builtin:virtual-source"]]]])))
    let virtualRows = await registry.suggestions(for: .init(trigger: "/", text: "virtual-source",
        replacementRange: NSRange(location: 0, length: 0), context: virtualContext))
    if !virtualRows.isEmpty { ownershipFailures.append("a CLI-owned synthetic source must not expose a same-named filesystem row") }
    let compactSource = checkout.appendingPathComponent(".claude/skills/compact/SKILL.md")
    try FileManager.default.createDirectory(at: compactSource.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "---\nname: compact\ndescription: custom compact witness\n---\ncustom resource".write(to: compactSource, atomically: true, encoding: .utf8)
    let compactRows = await registry.suggestions(for: .init(trigger: "/", text: "compact",
        replacementRange: NSRange(location: 0, length: 0), context: context))
    if !compactRows.contains(where: { FileManager.default.contentsEqual(atPath: $0.provenance.sourceIdentifier, andPath: compactSource.path) }) {
        ownershipFailures.append("a custom compact resource must remain separate from Array's typed operation")
    }
    let registered = checkout.appendingPathComponent(".pi/extensions/registered-owner.ts")
    try "export default 'registered native source'".write(to: registered, atomically: true, encoding: .utf8)
    let registeredContext = AgentCompletionContext(agentID: piContext.agentID, backend: .pi,
        checkoutRoot: checkout, arrayProjectRoot: root, trustState: .trusted,
        commandCapabilities: .init(interpretsLeadingSlash: false, canDelegateCommands: true,
            advertisedNames: [piNative.name], commandSourcePaths:
                PiRpcAgentRunner.parseCommandSourcePaths(["commands": [["name": piNative.name, "sourceInfo": ["path": registered.path]]]])))
    let registeredRows = await registry.suggestions(for: .init(trigger: "/", text: piNative.name,
        replacementRange: NSRange(location: 0, length: 0), context: registeredContext))
    if !registeredRows.contains(where: { $0.id != piNative.id && FileManager.default.contentsEqual(atPath: $0.provenance.sourceIdentifier, andPath: registered.path) })
        || AgentCommandCatalog.resolve(descriptorID: piNative.id, context: registeredContext) != nil {
        ownershipFailures.append("a CLI registration must replace same-name baseline identity with its actual source")
    }
    if let aliased = AgentCommandCatalog.allBaselines().first(where: { $0.surface == .providerSlash && !$0.aliases.isEmpty }),
       let backend = aliased.harness, let alias = aliased.aliases.first {
        let aliasContext = AgentCompletionContext(agentID: context.agentID, backend: backend,
            checkoutRoot: root.appendingPathComponent("alias-checkout"), arrayProjectRoot: root, trustState: .trusted,
            commandCapabilities: .init(interpretsLeadingSlash: true, canDelegateCommands: false, advertisedNames: [alias]))
        let aliasRows = await registry.suggestions(for: .init(trigger: "/", text: alias,
            replacementRange: NSRange(location: 0, length: 0), context: aliasContext))
        if !aliasRows.contains(where: { row in
            guard row.id == aliased.id, case let .command(invocation) = row.payload else { return false }
            return invocation.name == alias && invocation.nativeSlashText == "/" + alias
        }) { ownershipFailures.append("an alias-only advertisement must dispatch the advertised native name") }
    } else { ownershipFailures.append("missing aliased command fixture") }
    guard ownershipFailures.isEmpty else { throw Failure(message: ownershipFailures.joined(separator: "; ")) }
    guard capabilityFailures == 0 else { throw Failure(message: "menu/planner capability mismatch") }
    print("Slash command source identity and capability witnesses passed")
}
