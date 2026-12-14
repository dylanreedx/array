import AppKit
import ContinuumRevivedCore
import Foundation

/// `--harness-parity-check`: every `AgentHarness` has a decision for every
/// surface, and every production surface agrees with that decision
/// (`AgentHarnessCapability`, `docs/internals/providers.md` "Adding a harness").
///
/// Gemini shipped in 0.7.69 and Managed mode still knew only Claude Code and
/// Codex: each feature decided its harnesses with a hand-written list, so
/// nothing failed. This leg iterates `AgentHarness.allCases` and drives the real
/// supervisor, app delegate, workspace API, MCP binary and palette for each one,
/// then prints the harness x surface table. A new case does not compile until
/// the capability table and the fixture catalogue below decide it.
@MainActor
enum HarnessParityChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    /// The QA catalogue standing in for each CLI. Exhaustive on purpose.
    static func fixtureCatalogue(_ harness: AgentHarness) -> AgentHarnessCatalogSnapshot {
        switch harness {
        case .claudeCode: return AgentCatalogQAFixture.claude
        case .codex: return AgentCatalogQAFixture.codex
        case .gemini: return AgentCatalogQAFixture.gemini
        case .pi: return AgentHarnessCatalogSnapshot(harness: .pi, readiness: .ready, models: AgentCatalogQAFixture.pi)
        }
    }

    static func run() async throws {
        var mismatches: [String] = []
        var table: [AgentHarness: [(String, String)]] = [:]
        func record(_ harness: AgentHarness, _ surface: String, _ value: String, ok: Bool, _ detail: @autoclosure () -> String = "") {
            table[harness, default: []].append((surface, ok ? value : value + " MISMATCH"))
            if !ok { mismatches.append("\(harness.rawValue) / \(surface): \(value). \(detail())") }
        }

        let b = try WorkspaceAgentReportChecks.makeBench(label: "harness-parity", configureDelegate: { delegate in
            delegate.agentSupervisor = AgentSupervisor(store: AgentStore(smokeTest: false),
                                                       makeRunner: { _ in ScriptedAgentRunner(script: []) })
        })
        defer { b.tearDown() }
        let s = b.supervisor
        for harness in AgentHarness.allCases { AgentModelCatalog.shared.resetForQA(snapshot: fixtureCatalogue(harness)) }
        b.settings.set(true, forKey: AgentManagedModeConfig.enabledKey)
        s.configureManagedMode(defaults: b.settings)
        s.workspaceToolsPermission = { .free }
        b.f.api.approvalHandler = { _ in .allowForSession }
        let root = URL(fileURLWithPath: s.records[b.f.agentId]!.checkoutRoot, isDirectory: true)

        // The MCP catalogue as the real array-workspace-mcp binary serves it.
        let listed = try await WorkspaceAgentReportChecks.mcp(try b.configuration(for: b.f.agentId), [("tools/list", [:])])
        let servedTools = ((listed.first?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        guard let servedDelegate = servedTools.first(where: { $0["name"] as? String == "array_delegate" }),
              let servedHarness = ((servedDelegate["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])?["harness"] as? [String: Any] else {
            throw Failure(description: "array-workspace-mcp served no array_delegate harness parameter: \(servedTools.map { $0["name"] ?? "?" })")
        }
        let servedEnum = Set(servedHarness["enum"] as? [String] ?? [])
        let servedDescription = servedDelegate["description"] as? String ?? ""
        // pi reads the same JSON file directly, so the file on disk is a surface too.
        let fileTool = WorkspaceMCPToolCatalog.tool(named: "array_delegate")
        let fileEnum: Set<String> = {
            guard case .object(let properties)? = fileTool?.inputSchema["properties"],
                  case .object(let harness)? = properties["harness"], case .array(let values)? = harness["enum"] else { return [] }
            return Set(values.compactMap { if case .string(let text) = $0 { return text }; return nil })
        }()
        let phrase = "(\(AgentHarness.delegateTargetPhrase))"
        let texts: [(String, String)] = [
            ("served array_delegate description", servedDescription),
            ("tools JSON guideline", fileTool?.promptGuidelines.joined(separator: "\n") ?? ""),
            ("MCP server instructions", WorkspaceMCPToolCatalog.serverInstructions),
            ("agent guidance", WorkspaceMCPConfiguration.agentGuidance),
        ]
        for (name, text) in texts where !text.contains(phrase) {
            mismatches.append("\(name) does not name the delegate targets as \(phrase)")
        }

        let paletteRows = LaunchProfilePalette.agentHarnessRows(defaults: b.settings)
        let accountRowHarnesses = Set(s.settingsAccountRows().map(\.harness))

        for (index, harness) in AgentHarness.allCases.enumerated() {
            let catalogue = fixtureCatalogue(harness)
            guard let model = catalogue.seedModel else { throw Failure(description: "\(harness.rawValue) fixture lists no model") }
            for capability in AgentHarnessCapability.allCases {
                table[harness, default: []].append((capability.rawValue, harness.support(capability).description))
            }
            table[harness, default: []].append(("briefChannel", harness.managedLeadBriefChannel.description))

            // Managed mode: the policy and the supervisor's effective mode.
            let expectsManaged = harness.supports(.managedLead)
            let policy = AgentManagedModeConfig.mode(harness: harness, parent: nil, enabled: true)
            let cwd = root.appendingPathComponent("lead-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
            let lead = s.spawn(role: nil, prompt: nil, cwd: cwd, harness: harness, model: model, thinking: "")
            let effective = s.effectiveMode(for: lead)
            record(harness, "managed policy+supervisor", "\(policy)/\(effective)",
                   ok: (policy == .managed) == expectsManaged && (effective == .managed) == expectsManaged,
                   "table says managedLead \(harness.support(.managedLead))")
            let helper = s.spawn(role: nil, prompt: nil, cwd: cwd, harness: harness, model: model, thinking: "", parentAgentID: lead)
            record(harness, "helper mode", "\(s.effectiveMode(for: helper))", ok: s.effectiveMode(for: helper) == .free)

            // The lead brief over Array's SessionStart hook.
            let session = UUID().uuidString
            let started = s.managedHookReply(for: s.records[lead]!, payload: [
                "hook_event_name": "SessionStart", "source": "startup", "session_id": session])
            let hookBriefs = ((started?["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String)?.isEmpty == false
            record(harness, "SessionStart brief", hookBriefs ? "yes" : "no",
                   ok: hookBriefs == (expectsManaged && harness.managedLeadBriefChannel == .sessionStartHook))

            // Edit denial through the hook. Claude's is argv (`--managed-launch-check`).
            let denied = s.managedHookReply(for: s.records[lead]!, payload: [
                "hook_event_name": "PreToolUse", "session_id": session, "tool_name": "apply_patch"])
            let hookDenies = (denied?["hookSpecificOutput"] as? [String: Any])?["permissionDecision"] as? String == "deny"
            let deniesByHook: Bool
            switch harness {
            case .codex: deniesByHook = true
            case .claudeCode, .gemini, .pi: deniesByHook = false
            }
            record(harness, "edit deny hook", hookDenies ? "yes" : "no",
                   ok: hookDenies == deniesByHook && (!deniesByHook || harness.supports(.managedEditDeny)))

            // Workspace tools over MCP, from the app delegate's production gate.
            let mcp = b.f.delegate.workspaceMCPConfiguration(for: lead, harness: harness, projectStandards: false) != nil
            record(harness, "workspace MCP config", mcp ? "yes" : "no", ok: mcp == harness.supports(.workspaceMCP))

            // Accounts.
            let account = s.account(forAgent: lead) != nil
            record(harness, "account for agent", account ? "yes" : "no", ok: account == harness.supports(.accounts))
            let listed = accountRowHarnesses.contains(harness)
            record(harness, "Settings account rows", listed ? "yes" : "no", ok: listed == harness.supports(.accountSwitching))

            // Terminal face.
            let face = s.terminalFaceReadiness(for: lead)
            let refusedByHarness = face == .unavailable("Only Claude Code agents have a Terminal face.")
            record(harness, "terminal face", refusedByHarness ? "refused" : "offered",
                   ok: refusedByHarness != harness.supports(.terminalFace), "readiness \(face)")

            // Delegation through the production workspace API.
            let reply = b.f.api.dispatch(agentId: b.f.agentId, requestId: "parity-\(index)", op: "agent.delegate",
                                         payload: ["task": "parity \(harness.rawValue)", "title": "parity",
                                                   "idempotencyKey": "parity-key-\(index)", "harness": harness.rawValue,
                                                   "model": model])
            var delegated = "refused"
            if case let .result(result) = reply,
               let id = result["childAgentId"]?.string.flatMap(UUID.init(uuidString:)).map(AgentID.init(rawValue:)),
               s.records[id]?.harness == harness {
                delegated = "yes"
            }
            record(harness, "array_delegate", delegated, ok: (delegated == "yes") == harness.supports(.delegateTarget), "reply \(reply)")
            let named = servedEnum.contains(harness.rawValue) && fileEnum.contains(harness.rawValue)
            record(harness, "delegate schema enum", named ? "listed" : "absent",
                   ok: named == harness.supports(.delegateTarget), "served \(servedEnum.sorted()), file \(fileEnum.sorted())")

            // The New Agent palette offers every harness; the fixture makes each ready.
            let row = paletteRows.first { $0.harness == harness }
            record(harness, "palette New Agent row", row.map { $0.isSelectable ? "offered" : "unselectable" } ?? "absent",
                   ok: row?.isSelectable == true)

            // The helper cheap tier, decided in `HelperDefaultTier`.
            table[harness, default: []].append(("helperCheapTier", HelperDefaultTier.model(in: catalogue) ?? "inherits"))
        }
        let extra = servedEnum.union(fileEnum).subtracting(AgentHarness.delegateTargets.map(\.rawValue))
        if !extra.isEmpty { mismatches.append("delegate schema lists names that are no delegate target: \(extra.sorted())") }

        let surfaces = table[AgentHarness.allCases[0]]?.map(\.0) ?? []
        for surface in surfaces {
            let cells = AgentHarness.allCases.map { h in table[h]?.first { $0.0 == surface }?.1 ?? "UNDECIDED" }
            print("PARITY \(surface.padding(toLength: 28, withPad: " ", startingAt: 0)) " + zip(AgentHarness.allCases, cells)
                .map { "\($0.rawValue)=\($1)" }.joined(separator: " | "))
        }
        for harness in AgentHarness.allCases where table[harness]?.count != surfaces.count {
            mismatches.append("\(harness.rawValue) has \(table[harness]?.count ?? 0) decided surfaces, want \(surfaces.count)")
        }
        guard mismatches.isEmpty else {
            throw Failure(description: "harness parity: \(mismatches.count) mismatch(es):\n" + mismatches.joined(separator: "\n"))
        }
        print("WITNESS harness parity: \(AgentHarness.allCases.count) harnesses x \(surfaces.count) surfaces decided and served: PASS")
    }
}
