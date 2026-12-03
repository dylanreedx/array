import Foundation
import ContinuumRevivedCore

@MainActor
func checkCommandResourceWatch() async throws -> String {
    func require(_ value: Bool, _ message: String) throws {
        if !value { throw NSError(domain: "command-resource-watch", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    let personal = URL(fileURLWithPath: NSHomeDirectory())
    try require(personal.path.contains("/array-slash-command-check."), "run with the isolated slash-command wrapper")
    let cases: [(AgentHarness, String, Bool)] = [
        (.claudeCode, ".claude/commands", false), (.claudeCode, ".claude/commands", true),
        (.claudeCode, ".claude/skills/watch-witness", false), (.claudeCode, ".claude/skills/watch-witness", true),
        (.pi, ".pi/prompts", false), (.pi, ".pi/agent/prompts", true),
        (.pi, ".pi/skills/watch-witness", false), (.pi, ".pi/agent/skills/watch-witness", true),
        (.codex, ".codex/skills/watch-witness", false), (.codex, ".codex/skills/watch-witness", true)
    ]
    let probe = AgentCommandResourceWatcher { _ in }
    let probeID = AgentID(rawValue: UUID())
    probe.observe(agent: probeID, checkout: personal, harness: .claudeCode)
    try require(probe.directoryCount == 0, "watcher was not inert by default in check mode")
    AgentCommandResourceWatcher.enabledInChecks = true
    defer { AgentCommandResourceWatcher.enabledInChecks = false }
    probe.observe(agent: probeID, checkout: personal, harness: .claudeCode)
    let starts = probe.streamStartCount
    try require(starts > 0, "native watcher failed to start")
    for _ in 0..<20 { probe.observe(agent: probeID, checkout: personal, harness: .claudeCode) }
    let secondID = AgentID(rawValue: UUID())
    probe.observe(agent: secondID, checkout: personal, harness: .claudeCode)
    try require(probe.streamStartCount == starts, "unchanged/shared directories restarted the watcher")
    probe.remove(agent: probeID)
    probe.remove(agent: secondID)
    try require(probe.directoryCount == 0, "last agent removal retained directory watches")
    for (harness, relative, isPersonal) in cases {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("array-resource-watch-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = AgentModelConfig.resolvedFromDefaults()
        let store = AgentStore(applicationSupportDirectory: root.appendingPathComponent("store"))
        let id = AgentID(rawValue: UUID())
        try store.upsert(AgentRecord(id: id, displayName: "watch", harness: harness,
            model: config.model, thinking: config.thinking, cwd: root.path,
            createdAt: Date(), lastActivityAt: Date()))
        let supervisor = AgentSupervisor(store: store, makeRunner: { _ in WatchCommandRunner() })
        supervisor.restore()
        let provider = AgentCompletionProviderRegistry(providers: [AgentCommandCompletionProvider()])
        func rows() async -> [AgentCompletion] {
            await provider.suggestions(for: .init(trigger: "/", text: "watch-witness",
                replacementRange: NSRange(location: 0, length: 0), context: supervisor.completionContext(for: id)))
        }
        var notifications = 0
        let token = supervisor.addTurnCapabilitiesObserver { changed in
            if changed == id { notifications += 1 }
        }
        defer { supervisor.removeTurnCapabilitiesObserver(token) }
        try require(await rows().isEmpty, "fixture unexpectedly has command")
        let before = supervisor.completionContext(for: id)
        // Start with NO provider directories: creating the entire tree must work.
        let directory = (isPersonal ? personal : root).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(relative.contains("skills") ? "SKILL.md" : "watch-witness.md")
        try "---\ndescription: first description\n---\nbody".write(to: file, atomically: true, encoding: .utf8)
        func awaitChange(from previous: AgentCompletionContext?) async -> Bool {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if supervisor.completionContext(for: id) != previous { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return false
        }
        try require(await awaitChange(from: before), "file addition did not invalidate production completion context")
        try require(notifications > 0, "open menu observers were not notified")
        let added = await rows()
        try require(added.count == 1 && added[0].detail?.contains("first description") == true,
                    "added command did not reach provider")
        try await Task.sleep(for: .milliseconds(400))
        let beforeEdit = supervisor.completionContext(for: id)
        try "---\ndescription: edited description\n---\nbody".write(to: file, atomically: false, encoding: .utf8)
        try require(await awaitChange(from: beforeEdit), "in-place file edit did not invalidate context")
        try require(await rows().first?.detail?.contains("edited description") == true, "edited metadata stayed stale")
        try await Task.sleep(for: .milliseconds(400))
        let beforeDelete = supervisor.completionContext(for: id)
        try FileManager.default.removeItem(at: file)
        try require(await awaitChange(from: beforeDelete), "file removal did not invalidate context")
        try require(await rows().isEmpty, "removed command remained in provider")
        try await Task.sleep(for: .milliseconds(400))
        let beforeReplace = supervisor.completionContext(for: id)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "---\ndescription: replacement description\n---\nbody".write(to: file, atomically: true, encoding: .utf8)
        try require(await awaitChange(from: beforeReplace), "directory replacement did not invalidate context")
        try require(await rows().count == 1, "recreated directory was no longer watched")
        try FileManager.default.removeItem(at: file)
        print("resource watch: \(harness.rawValue) \(isPersonal ? "personal" : "project") \(relative) passed")
    }
    return "command resource watch passed: missing directory creation, add, in-place edit, removal, observer notification and production context/provider outcomes"
}

private final class WatchCommandRunner: AgentRunning, @unchecked Sendable {
    var commandCapabilities: AgentSessionCommandCapabilities { .claudeOneShot }
    func run(prompt: AgentPrompt, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) throws {}
    func stop() {}
    func observeRuntimeObservations(_ handler: @escaping @Sendable (AgentRuntimeObservation) -> Void) {}
    func observeSpawnRequests(_ handler: @escaping @Sendable (SpawnRequest) -> Void) {}
}
