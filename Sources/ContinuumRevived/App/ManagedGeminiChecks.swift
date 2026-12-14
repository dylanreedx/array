import AppKit
import ContinuumRevivedCore
import Foundation

/// `--managed-mode-gemini-check`: a Gemini lead under Managed mode, through the
/// production supervisor, `productionRunner`, the real `GeminiAgentRunner` and
/// a fake `agy acp` that logs every JSON-RPC frame with its pid. agy has no
/// hooks, so the Managed brief rides the session's `systemPrompt.append`.
@MainActor
enum ManagedGeminiChecks {
    typealias Bench = WorkspaceAgentReportChecks.Bench
    static let model = "google/gemini-4-hydrogen-low"
    static func expect(_ value: Bool, _ message: String) throws {
        try ManagedModeChecks.expect(value, "Gemini: " + message)
    }

    /// Opens any session (new or resumed), answers one prompt per turn.
    static func fakeAgy(log: URL) -> String {
        FakeCLILifecycleChecks.protectPython("""
        #!/usr/bin/env python3
        import json, os, sys
        if sys.argv[1:2] != ["acp"]:
            sys.exit(2)
        def send(obj):
            print(json.dumps(obj), flush=True)
        for raw in sys.stdin:
            if not raw.strip():
                continue
            msg = json.loads(raw)
            with open(\(String(reflecting: log.path)), "a") as f:
                f.write(json.dumps({"pid": os.getpid(), "cwd": os.getcwd(), "frame": msg}) + "\\n")
            mid, method, params = msg.get("id"), msg.get("method"), msg.get("params") or {}
            if method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "gemini-" + str(os.getpid())}})
            elif method == "session/prompt":
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            elif mid is not None:
                send({"jsonrpc": "2.0", "id": mid, "result": {}})
        """)
    }

    struct Opened { let pid: Int; let method: String; let appended: String? }

    static func run() async throws {
        let b = try WorkspaceAgentReportChecks.makeBench(label: "managed-gemini"); defer { b.tearDown() }
        let log = b.binDir.appendingPathComponent("agy-frames.jsonl")
        let fake = b.binDir.appendingPathComponent("agy")
        try fakeAgy(log: log).write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        AgentModelCatalog.shared.resetForQA(snapshot: .init(harness: .gemini, readiness: .ready, models: [model]))
        b.settings.set(true, forKey: AgentManagedModeConfig.enabledKey)
        let s = b.supervisor

        func workDir() throws -> URL {
            let cwd = b.binDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
            return cwd.resolvingSymlinksInPath()
        }
        func sessions(in cwd: URL) -> [Opened] {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { line -> Opened? in
                guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      URL(fileURLWithPath: row["cwd"] as? String ?? "").resolvingSymlinksInPath() == cwd,
                      let frame = row["frame"] as? [String: Any], let method = frame["method"] as? String,
                      ["session/new", "session/resume", "session/load"].contains(method) else { return nil }
                let params = frame["params"] as? [String: Any]
                let appended = (((params?["_meta"] as? [String: Any])?["antigravity"] as? [String: Any])?["systemPrompt"]
                    as? [String: Any])?["append"] as? String
                return Opened(pid: row["pid"] as? Int ?? 0, method: method, appended: appended)
            }
        }
        func turn(_ text: String, _ id: AgentID) async throws {
            let before = s.records[id]?.latestTurnAt
            try expect(s.send(text, to: id), "send refused for \(text)")
            try await AgentPresenceChecks.eventually("Gemini turn \(text) did not settle", timeout: 15) {
                s.records[id]?.latestTurnAt != before && !s.isRunning(id)
            }
        }
        let brief = ManagedLeadHookState.brief

        // 1. Policy: a top-level Gemini agent is a Managed lead; its helper is Free.
        let leadCwd = try workDir()
        let lead = s.spawn(role: nil, prompt: nil, cwd: leadCwd, harness: .gemini, model: model, thinking: "")
        try expect(s.records[lead]?.mode == .managed && s.effectiveMode(for: lead) == .managed,
                   "top-level Gemini agent is not Managed: record \(String(describing: s.records[lead]?.mode)), effective \(s.effectiveMode(for: lead))")
        try expect(s.showsManagedIndicator(for: lead), "Managed indicator hidden for a Gemini lead")
        let helperCwd = try workDir()
        let helper = s.spawn(role: nil, prompt: nil, cwd: helperCwd, harness: .gemini, model: model, thinking: "",
                             parentAgentID: lead)
        try expect(s.records[helper]?.mode == .free && s.effectiveMode(for: helper) == .free,
                   "Gemini helper is not Free: \(String(describing: s.records[helper]?.mode))")
        print("WITNESS gemini lead Managed, helper Free: PASS")

        // 2. The lead's session carries the brief; the helper's does not.
        try await turn("lead turn", lead)
        let leadOpened = sessions(in: leadCwd)
        try expect(leadOpened.count == 1 && leadOpened[0].method == "session/new"
                   && leadOpened[0].appended?.contains(brief) == true,
                   "Managed lead session lacks the brief: \(leadOpened.map { ($0.method, $0.appended ?? "nil") })")
        try await turn("helper turn", helper)
        let helperOpened = sessions(in: helperCwd)
        try expect(!helperOpened.isEmpty && helperOpened.allSatisfy { $0.appended?.contains(brief) != true },
                   "helper session carried the Managed brief: \(helperOpened.map { $0.appended ?? "nil" })")
        print("WITNESS gemini brief only for the Managed lead: PASS")

        // 3. A same-mode turn reuses the process; a switch to Free relaunches it
        //    at the next turn, and the resumed session drops the brief.
        try await turn("lead again", lead)
        try expect(sessions(in: leadCwd).count == 1, "same-mode turn relaunched: \(sessions(in: leadCwd).map(\.method))")
        try expect(s.setMode(.free, for: lead), "switch to Free refused")
        try expect(sessions(in: leadCwd).count == 1, "switch relaunched before the next turn")
        try await turn("free turn", lead)
        let afterFree = sessions(in: leadCwd)
        try expect(afterFree.count == 2 && afterFree[1].pid != afterFree[0].pid && afterFree[1].method == "session/resume"
                   && afterFree[1].appended?.contains(brief) != true,
                   "Free switch did not resume a fresh process without the brief: \(afterFree.map { ($0.pid, $0.method, $0.appended ?? "nil") })")
        try expect(s.effectiveMode(for: lead) == .free, "lead still Managed after the switch")

        // 4. And back: Managed again brings the brief back on a fresh process.
        try expect(s.setMode(.managed, for: lead), "switch to Managed refused")
        try await turn("managed turn", lead)
        let afterManaged = sessions(in: leadCwd)
        try expect(afterManaged.count == 3 && afterManaged[2].pid != afterManaged[1].pid
                   && afterManaged[2].appended?.contains(brief) == true,
                   "Managed switch did not resume with the brief: \(afterManaged.map { ($0.pid, $0.method, $0.appended ?? "nil") })")
        print("WITNESS gemini mode switch applies at the next turn: PASS")
    }
}
