import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import Foundation

/// One bad line, file or peer message must never take Array down. Each case fed
/// the input that used to trap; run one alone with `--untrusted-input-check <name>`.
/// Blocking entry for the synchronous top level of main.swift.
func runUntrustedInputChecksBlocking(only: String? = nil) {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        do { try await runUntrustedInputChecks(only: only) } catch {
            fputs("UNTRUSTED INPUT FAIL: \(error)\n", stderr)
            exit(1)
        }
        done.signal()
    }
    done.wait()
}

func runUntrustedInputChecks(only: String? = nil) async throws {
    func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard !condition() else { return }
        fputs("UNTRUSTED INPUT FAIL: \(message)\n", stderr)
        exit(1)
    }
    func block(_ id: String) -> AgentBlock {
        AgentBlock(id: AgentNodeID(rawValue: id)!, kind: .paragraph, payload: .paragraph([.text("x")]))
    }
    func entry(_ id: String, _ blockID: String) -> AgentEntry {
        AgentEntry(id: AgentNodeID(rawValue: id)!, role: .assistant, provenance: .localNotice(reason: "untrusted"),
                   lifecycle: .finished, blocks: [block(blockID)])
    }

    let trapping = "http://["
    func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("untrusted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    let cases: [(String, () async throws -> Void)] = [
        ("token-counts", {
            var translator = ClaudeEventTranslator(runToken: "untrusted")
            _ = translator.translate(line: #"{"type":"system","subtype":"init","session_id":"s"}"#)
            _ = translator.translate(line: #"{"type":"assistant","session_id":"s","message":{"id":"m","role":"assistant","content":[{"type":"text","text":"hi"}],"usage":{"input_tokens":9223372036854775807,"cache_read_input_tokens":9223372036854775807}}}"#)
            _ = translator.translate(line: #"{"type":"result","subtype":"success","session_id":"s","uuid":"u","usage":{"input_tokens":9223372036854775807,"output_tokens":9223372036854775807},"modelUsage":{"a":{"inputTokens":9223372036854775807,"cacheReadInputTokens":9223372036854775807}}}"#)
        }),
        ("quota-percent", {
            let snapshot = AgentAccountQuota.claudeSnapshot(
                rateLimitInfo: ["unifiedWindows": ["five_hour": ["utilization": 1e300, "resetsAt": 1_787_765_400]]],
                observedAt: Date(timeIntervalSince1970: 0))
            let window = snapshot?.window(.fiveHour)
            expect(window != nil && window?.percentText == nil, "an impossible utilization reads unknown")
        }),
        ("shell-duration", {
            let shell = AgentShellInvocation(command: "sleep 1", duration: 1e30, status: .succeeded)
            expect(shell.durationText == nil, "an impossible duration is not shown")
        }),
        ("tool-duration", {
            let key = AgentToolDetailKey(
                scope: AgentToolDetailScope(agentID: "a", threadID: "t", turnID: "u", provider: "codex")!,
                providerItemID: "item")
            let record = AgentToolDetailRecord(
                identity: key, status: .completed, startedAt: Date(timeIntervalSince1970: 0),
                endedAt: Date(timeIntervalSince1970: 1e30), updatedAt: Date(timeIntervalSince1970: 0))
            _ = AgentToolDetailPresenter.compact(record)
            _ = AgentToolDetailPresenter.expanded(record)
        }),
        ("browser-bounds", {
            let context = BrowserElementContext(
                pageURL: "u", pageTitle: "t", selectorPath: "p", outerHTMLExcerpt: "", textExcerpt: "",
                computedStyleSummary: "", boundingBox: .init(x: 1e300, y: -.infinity, width: 12, height: 1.5))
            expect(BrowserElementPromptComposer.compose(context: context).contains("w=12 h=1.50"), "ordinary bounds keep their form")
        }),
        ("language-server-id", {
            let rpc = JSONRPCLanguageServerTransport(stream: HugeIDByteStream())
            let reply = try await rpc.request(method: "probe", params: .null)
            expect(reply == .string("ok"), "a reply after an impossible id still correlates")
            await rpc.stop()
        }),
        ("stacking-position", {
            for raw in ["[0]", "[1]", "[-3]", "[7e200]"] {
                let value = try JSONDecoder().decode([FracIndex].self, from: Data(raw.utf8))[0].value
                expect(value > 0 && value < 1, "\(raw) is pulled inside the interval")
            }
            for rank in [Int.max, Int.min] {
                let value = FracIndex.fromLegacyRank(rank).value
                expect(value > 0 && value < 1, "legacy rank \(rank) is inside the interval")
            }
        }),
        ("duplicate-tile", {
            func tile(_ title: String) -> Tile {
                Tile(id: UUID(uuidString: "00000000-0000-4000-8000-0000000000AA")!, kind: .note, title: title,
                     frame: TileFrame(x: 0, y: 0, width: 400, height: 300), zPosition: .first, runtimeRef: nil, metadata: TileMetadata())
            }
            let canvas = CanvasState(viewport: CanvasViewport(x: 0, y: 0, zoom: 1), tiles: [tile("one"), tile("two")], groups: [], lastActiveTileId: nil)
            let result = CanvasEngine.sanitizePersistedCanvas(canvas)
            expect(result.changed && result.canvas.tiles.count == 2, "both tiles survive a load")
            expect(Set(result.canvas.tiles.map(\.id)).count == 2, "each tile ends with its own id")
            expect(result.canvas.tiles.map(\.title) == ["one", "two"] && result.canvas.tiles[0].id == tile("").id, "the first keeps the id; order and content are kept")
            // The next save writes these; the next load must find nothing left to repair.
            let reloaded = CanvasEngine.sanitizePersistedCanvas(result.canvas)
            expect(!reloaded.changed && reloaded.canvas.tiles.count == 2, "a repaired canvas stays repaired across save and reload")
        }),
        ("duplicate-rows", {
            let id = UUID(), now = Date(timeIntervalSince1970: 1_000)
            func row(_ title: String) -> AgentInboxRow {
                AgentInboxRow(id: id, title: title, workspaceName: "w", workspaceId: UUID(), state: .ready, attention: .none,
                              lifecycle: .active, createdAt: now)
            }
            let bounded = InboxSort.boundedForInbox(rows: [row("a"), row("b")], now: now)
            expect(bounded.rows.count >= 1, "rows sharing an id still lay out")
            let remainder = FanoutRemainder(parentId: id, hiddenChildIDs: [], hiddenDescendantIDs: [], afterRowID: id,
                                            hiddenWorking: 1, hiddenNeedsYou: 0, hiddenFailed: 0, isExpanded: false)
            let other = FanoutRemainder(parentId: id, hiddenChildIDs: [], hiddenDescendantIDs: [], afterRowID: id,
                                        hiddenWorking: 2, hiddenNeedsYou: 0, hiddenFailed: 0, isExpanded: false)
            expect(BoundedInbox(rows: [], remainders: [remainder, other]).remainderByParent[id] == remainder, "the first remainder wins")
        }),
        ("sidebar-clear-marks", {
            let suite = "continuum.untrusted-input.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let id = "abcdef00-0000-4000-8000-000000000001"
            func mark(_ sequence: Int) -> String { "{\"sequence\":\(sequence),\"activityAt\":0,\"clearedAt\":0}" }
            defaults.set(Data("{\"\(id)\":\(mark(1)),\"\(id.uppercased())\":\(mark(2))}".utf8), forKey: SidebarClearMarks.defaultsKey)
            let loaded = SidebarClearMarks.load(from: defaults)
            expect(loaded.count == 1, "two spellings of one id load as one mark")
            expect(loaded.values.first?.sequence == 2, "the newer mark wins, whichever spelling the dictionary lists first")
        }),
        ("saved-transcript", {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("untrusted-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let agentID = AgentID(rawValue: UUID())
            let store = AgentTranscriptStore(root: root)
            let first = entry("entry.one", "block.one")
            try await store.saveSnapshot(agentID: agentID, sessionID: "s", document: AgentDocument(entries: [first, entry("entry.two", "block.two")]))
            // The saver validates, so damage the file the way an older build could.
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
            let snapshot = files.first { $0.lastPathComponent == "snapshot.json" }!
            let text = try String(contentsOf: snapshot, encoding: .utf8).replacingOccurrences(of: "entry.two", with: "entry.one")
            try Data(text.utf8).write(to: snapshot)
            var refused = false
            do { _ = try await store.load(agentID: agentID, sessionID: "s") } catch { refused = true }
            expect(refused, "a damaged transcript is refused, not trapped on")
        }),
        ("shared-transcript", {
            var mirror = SharedAgentTranscriptWire.Mirror()
            var refused = false
            do { _ = try mirror.install(.init(entries: [entry("e", "b1"), entry("e", "b2")], omittedEntries: 0)) } catch { refused = true }
            expect(refused && mirror.document.entries.isEmpty, "a peer checkpoint with a repeated entry id is refused")
            refused = false
            do { _ = try mirror.install(.init(entries: [entry("e1", "b"), entry("e2", "b")], omittedEntries: 0)) } catch { refused = true }
            expect(refused, "a peer checkpoint with a repeated block id is refused")
            _ = try mirror.install(.init(entries: [entry("e1", "b1"), entry("e2", "b2")], omittedEntries: 1))
            expect(mirror.document.entries.count == 3, "an ordinary checkpoint still installs")
        }),
        ("language-server-header", {
            var framer = LSPContentLengthFramer()
            var refused = false
            do { _ = try framer.append(Data("Content-Length:\r\n\r\n".utf8)) } catch { refused = true }
            expect(refused, "a header with no length is refused")
        }),
        ("standards-cursor", {
            let rule = ProjectStandardRule(id: "s/rule", text: String(repeating: "word ", count: 20_000))
            let index = ProjectStandardsIndex(standards: [ProjectStandard(
                id: "s", path: "docs/standards/s.md", title: "s", appliesWhen: "always", version: "sha256:ab",
                rules: [rule])], issues: [], version: "sha256:ab")
            var request = StandardsReadRequest(standards: ["s"])
            guard case let .page(first) = StandardsReadPage.answer(request, index: index), let cursor = first.nextCursor else {
                return expect(false, "a long rule pages")
            }
            var base64 = cursor.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while base64.count % 4 != 0 { base64.append("=") }
            var fields = String(decoding: Data(base64Encoded: base64)!, as: UTF8.self).components(separatedBy: ":")
            fields[fields.count - 1] = "9999"
            request.cursor = Data(fields.joined(separator: ":").utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
            guard case let .failure(error) = StandardsReadPage.answer(request, index: index) else {
                return expect(false, "an edited cursor is refused")
            }
            expect(error.code == .invalidRequest, "an edited cursor is an invalid request")
        }),
        ("git-pointer-file", {
            let root = try scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            try Data("gitdir: \(trapping)\n".utf8).write(to: root.appendingPathComponent(".git"))
            expect(ManagedStrictLead.claudeSandbox(checkoutRoot: root.path)["enabled"] as? Bool == true,
                   "a damaged .git file still yields a sandbox")
        }),
        ("codex-session-index", {
            let root = try scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let rollout = root.appendingPathComponent("rollout.jsonl")
            try Data().write(to: rollout)
            try Data("{\"url\":\"\(trapping)\",\"thread_name\":\"x\"}\n".utf8)
                .write(to: root.appendingPathComponent("session_index.jsonl"))
            let snapshot = CodexAgentStateReader(sessionsRoot: root).read(storeURL: rollout, asOf: Date())
            expect(snapshot.title != "x", "an index row for another file names nothing")
        }),
        ("external-session-folder", {
            let session = ExternalAgentSession(
                provider: .codex, sessionId: "s", pid: nil, cwd: trapping, title: nil, status: .idle,
                startedAt: Date(timeIntervalSince1970: 0), host: .unknown, transcriptURL: nil)
            let context = ExternalSessionRows.Context(
                projects: [], currentWorkspaceId: nil, currentWorkspaceName: nil, currentWorkspaceProjectIds: [],
                ownedSessionIds: [], shellTileTitles: [:])
            let rows = ExternalSessionRows.rows(
                from: ExternalSessionSnapshot(sessions: [session]), context: context, now: Date())
            expect(rows.count == 1, "a session with an odd folder is still a row")
        }),
        ("shared-file-tile", {
            let tile = Tile(id: UUID(), kind: .file, title: "f", frame: TileFrame(x: 0, y: 0, width: 400, height: 300),
                            zPosition: .first, runtimeRef: nil, metadata: TileMetadata(filePath: trapping))
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("untrusted-root", isDirectory: true)
            expect(SharedArtifactSource.resolve(tile: tile, projectRoot: root) == nil, "a tile outside the project is not shared")
        }),
        ("duplicate-project", {
            let id = UUID()
            func entry(_ name: String) -> ProjectEntry {
                ProjectEntry(id: id, name: name, rootPath: "/tmp/\(name)", workspaceId: nil, lastOpenedAt: Date(timeIntervalSince1970: 0), pinned: false)
            }
            var registry = Registry.empty()
            registry.projects = [entry("first"), entry("second")]
            expect(registry.projectsByID.count == 1 && registry.projectsByID[id]?.name == "first",
                   "a project id listed twice resolves to its first entry")
        }),
        ("corrupt-dates", {
            let impossible = [Date(timeIntervalSinceReferenceDate: -1e300), Date(timeIntervalSinceReferenceDate: 1e300),
                              Date(timeIntervalSinceReferenceDate: .infinity)]
            for start in impossible {
                expect(!AgentBackgroundJobText.uptime(since: start, now: Date()).isEmpty, "an impossible start date still reads as a duration")
                expect(!AgentBackgroundJobText.uptime(since: Date(), now: start).isEmpty, "an impossible clock still reads as a duration")
            }
            expect(UntrustedNumber.wholeSeconds(.nan) == 0, "NaN seconds read as zero")
            expect(UntrustedNumber.wholeSeconds(90.9) == 90 && UntrustedNumber.wholeSeconds(-5.5) == -5, "ordinary spans keep their value")
            expect(UntrustedNumber.wholeSeconds(1e300) > 0 && UntrustedNumber.wholeSeconds(-1e300) < 0, "huge spans saturate")
        }),
        ("task-ledger-references", {
            let root = try scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let handle = try CompanionTaskLedger(applicationSupportDirectory: root).beginUnknown(agentID: UUID())
            // Remove the run's task from the saved journal, as a crash or an older build could.
            let journal = root.appendingPathComponent("companion-tasks/ledger.journal")
            var rewritten = Data()
            for line in try Data(contentsOf: journal).split(separator: UInt8(ascii: "\n")) {
                var object = try JSONSerialization.jsonObject(with: Data(line)) as! [String: Any]
                if let pairs = object["tasks"] as? [Any] {
                    var kept: [Any] = []
                    var index = 0
                    while index + 1 < pairs.count {
                        if (pairs[index] as? String) != handle.taskID.uuidString { kept += [pairs[index], pairs[index + 1]] }
                        index += 2
                    }
                    object["tasks"] = kept
                }
                rewritten.append(try JSONSerialization.data(withJSONObject: object)); rewritten.append(UInt8(ascii: "\n"))
            }
            try rewritten.write(to: journal)
            let reopened = try CompanionTaskLedger(applicationSupportDirectory: root)
            var refused = false
            do { _ = try reopened.reserveAdmission(parent: handle) } catch { refused = true }
            expect(refused, "a run whose task is gone is refused, not trapped on")
        }),
        ("codex-rollout-folder", {
            let root = try scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let rollout = root.appendingPathComponent("rollout.jsonl")
            let meta = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"t\",\"cwd\":\"\(trapping)\",\"timestamp\":\"2026-01-01T00:00:00Z\"}}\n"
            try Data(meta.utf8).write(to: rollout)
            let snapshot = CodexAgentStateReader(sessionsRoot: root).read(storeURL: rollout, asOf: Date())
            expect(snapshot.title == "[", "the folder name of an odd cwd is its last component, got \(snapshot.title ?? "nil")")
        }),
        ("hostile-text", {
            let root = try scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            try hostileTextSweep(checkout: root)
        }),
    ]
    for (name, body) in cases where only == nil || only == name {
        try await body()
        print("untrusted input ok: \(name)")
    }
    expect(only == nil || cases.contains { $0.0 == only }, "unknown case \(only ?? "")")
}

/// Every provider reader and link resolver, fed text no CLI should send. There
/// is nothing to assert beyond returning: a trap ends the leg, after naming the
/// text that caused it.
private func hostileTextSweep(checkout: URL) throws {
    let hostile = [
        "", " ", ":", "http:", "https:", "http://", "http://[", "https://x:y", "HTTP://[", "file:", "file://[",
        "file:http:%5B", "http:/%5B", "gitdir:", "~", "../..", "%", "a\u{0}b", "9223372036854775807", "1e300",
        "git -C http://[ status", "echo x || 'http://127.0.0.1:8025').replace(/\\/+$/, '')",
        "cd http://[ && git commit -m x", "[x](http://[)", "./http://[", String(repeating: "a/", count: 20_000),
    ]
    func line(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    for (index, text) in hostile.enumerated() {
        fputs("hostile text #\(index): \(text.prefix(60))\n", stderr)
        let input: [String: Any] = ["command": text, "file_path": text, "path": text, "cwd": text, "url": text,
                                    "workdir": text, "pattern": text, "notebook_path": text]
        var claude = [try line(["type": "system", "subtype": "init", "session_id": "s", "cwd": text])]
        for tool in ["Bash", "Read", "Write", "Edit", "NotebookEdit", "Grep", "Glob", "WebFetch", "Agent"] {
            claude.append(try line(["type": "assistant", "session_id": "s", "cwd": text, "message": [
                "id": "m\(tool)", "role": "assistant",
                "content": [["type": "tool_use", "id": tool, "name": tool, "input": input]]]]))
            claude.append(try line(["type": "user", "session_id": "s", "cwd": text,
                                    "toolUseResult": ["filePath": text, "stdout": text, "cwd": text],
                                    "message": ["role": "user", "content": [
                                        ["type": "tool_result", "tool_use_id": tool, "content": text]]]]))
        }
        claude.append(try line(["type": "user", "cwd": text, "message": [
            "role": "user", "content": "<bash-input>\(text)</bash-input>"]]))
        claude.append(text)

        var codex = [try line(["type": "thread.started", "thread_id": text])]
        for phase in ["item.started", "item.completed"] {
            codex.append(try line(["type": phase, "item": [
                "id": "c", "type": "command_execution", "command": text, "cwd": text, "aggregated_output": text,
                "status": "completed", "exit_code": 0]]))
            codex.append(try line(["type": phase, "item": [
                "id": "f", "type": "file_change", "status": "completed", "changes": [["path": text, "kind": "update"]]]]))
        }
        codex.append(try line(["type": "response_item", "payload": [
            "type": "function_call", "call_id": "r", "name": "shell",
            "arguments": try line(["command": ["bash", "-lc", text], "workdir": text])]]))
        codex.append(text)

        var server: [String] = []
        for method in ["item/started", "item/completed"] {
            for item: [String: Any] in [
                ["id": "c", "type": "commandExecution", "command": text, "cwd": text, "status": "completed",
                 "commandActions": [["type": "read", "command": text, "path": text, "name": text]]],
                ["id": "f", "type": "fileChange", "status": "completed",
                 "changes": [["path": text, "kind": ["type": "update", "movePath": text], "diff": text]]],
                ["id": "i", "type": "imageView", "path": text],
                ["id": "a", "type": "collabAgentToolCall", "agentPath": text, "prompt": text, "status": "completed"],
                ["id": "s", "type": "subAgentActivity", "agentPath": text, "agentThreadId": text, "kind": "started"],
            ] {
                server.append(try line(["method": method, "params": ["threadId": "t", "turnId": "u", "item": item]]))
            }
        }
        server.append(text)

        var pi = [try line(["type": "session", "id": "s", "cwd": text])]
        for tool in ["bash", "read", "write", "edit", "grep"] {
            pi.append(try line(["type": "tool_execution_start", "toolCallId": tool, "toolName": tool, "args": input]))
            pi.append(try line(["type": "tool_execution_end", "toolCallId": tool, "toolName": tool,
                                "result": ["content": [["type": "text", "text": text]], "details": ["path": text]]]))
            pi.append(try line(["type": "message", "message": ["role": "assistant", "content": [
                ["type": "toolCall", "id": tool, "name": tool, "arguments": input]]]]))
        }
        pi.append(text)

        for directory in [checkout, nil] {
            var claudeTranslator = ClaudeEventTranslator(workingDirectory: directory)
            _ = claudeTranslator.translate(stream: claude)
            var codexTranslator = CodexEventTranslator(workingDirectory: directory)
            _ = codexTranslator.translate(stream: codex)
            var serverTranslator = CodexAppServerEventTranslator(workingDirectory: directory)
            _ = serverTranslator.translate(stream: server)
            var piTranslator = PiEventTranslator(workingDirectory: directory)
            _ = piTranslator.translate(stream: pi)
        }
        _ = ClaudeSessionTranscriptReader.parse(lines: claude, threadId: "t")
        _ = CodexSessionTranscriptReader.parse(lines: codex, threadId: "t")
        _ = PiSessionTranscriptReader.parse(lines: pi, threadId: "t")
        _ = AgentGitOperationClassifier.operations(in: text)
        _ = AgentLocalFileLinkResolver.resolve(destination: text, checkoutRoot: checkout)
        var framer = LSPContentLengthFramer()
        _ = try? framer.append(Data("Content-Length: \(text)\r\n\r\n{}".utf8))
        _ = StandardsReadPage.answer(StandardsReadRequest(cursor: text),
                                     index: ProjectStandardsIndex(standards: [], issues: []))
    }
}

/// Answers each request with an id no request could have, then the real one.
private final class HugeIDByteStream: @unchecked Sendable, LanguageServerByteStream {
    private let lock = NSLock()
    private var receive: (@Sendable (Data) -> Void)?
    func start(_ receive: @escaping @Sendable (Data) -> Void, _ terminated: @escaping @Sendable (Error?) -> Void) async throws {
        lock.withLock { self.receive = receive }
    }
    func write(_ data: Data) async throws {
        let receiver = lock.withLock { receive }
        for id in ["1e300", "1"] {
            receiver?(LSPContentLengthFramer.frame(Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\"ok\"}".utf8)))
        }
    }
    func stop() async {}
}
