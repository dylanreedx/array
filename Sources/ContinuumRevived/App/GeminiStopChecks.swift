import AppKit
import ContinuumRevivedCore

/// `--gemini-stop-check`: the composer's Stop on a Gemini agent, through
/// `AgentSupervisor.accept(.stop)`, the production runner and transport, and a
/// fake `agy acp` that timestamps what it receives. The default 5 second
/// `interruptGrace` is left alone: it is the delay under test. Also the notice
/// for a stored session agy no longer has. Each witness prints its verdict.
@MainActor
enum GeminiStopChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    /// What the fake saw: `prompt`, `cancel` (with the turn it landed in) or `end`.
    struct Entry: Decodable { let t: Double; let kind: String; let turn: String? }

    static func run() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("array-gemini-stop-\(UUID().uuidString)", isDirectory: true)
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        let work = root.appendingPathComponent("work", isDirectory: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let log = root.appendingPathComponent("agy.jsonl")
        try installFake(in: bin, log: log)
        let originalPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        setenv("PATH", "\(bin.path):\(originalPath)", 1)
        defer { setenv("PATH", originalPath, 1) }

        func entries() -> [Entry] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
                .compactMap { try? JSONDecoder().decode(Entry.self, from: Data($0.utf8)) }
        }
        func eventually(_ what: String, timeout: TimeInterval = 15, _ condition: @MainActor () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw Failure(description: "gemini stop: never happened: \(what); agy saw \(entries())")
        }
        func makeSupervisor(_ store: URL) -> AgentSupervisor {
            AgentSupervisor(
                store: AgentStore(applicationSupportDirectory: store),
                makeRunner: { AgentSupervisor.productionRunner(for: $0, hostInstructions: HostLaunchInstructions(sources: [])) },
                submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: store, debounceInterval: 0))
        }
        final class Seen { var events: [AgentRuntimeEvent] = [] }
        func agent(_ name: String) throws -> (AgentSupervisor, AgentID, Seen, Task<Void, Never>, URL) {
            try? fm.removeItem(at: log)
            let store = root.appendingPathComponent(name, isDirectory: true)
            let supervisor = makeSupervisor(store)
            let id = supervisor.spawn(role: nil, prompt: nil, cwd: work, harness: .gemini,
                                      model: "google/gemini-4-hydrogen-low", thinking: "")
            let seen = Seen()
            let stream = supervisor.events(for: id)
            let task = Task { @MainActor in for await event in stream { seen.events.append(event) } }
            return (supervisor, id, seen, task, store)
        }
        func outcomes(_ seen: Seen) -> [TurnOutcome] {
            seen.events.compactMap { if case let .turnCompleted(_, _, outcome, _) = $0 { return outcome }; return nil }
        }
        var red: [String] = []
        func witness(_ name: String, _ ok: Bool, _ detail: String) {
            print("WITNESS \(name): \(ok ? "PASS" : "FAIL") — \(detail)")
            if !ok { red.append(name) }
        }
        func seconds(_ value: Double?) -> String { value.map { String(format: "%.2fs", $0) } ?? "never" }

        // 1. Stop during a running turn reaches agy at once, and keeps the session.
        do {
            let (supervisor, id, seen, task, _) = try agent("running")
            defer { supervisor.stopAll(); task.cancel() }
            guard supervisor.send("LONG", to: id) else { throw Failure(description: "gemini stop: send refused") }
            try await eventually("the turn started") { entries().contains { $0.kind == "prompt" } }
            try await Task.sleep(for: .milliseconds(300))
            let pressed = Date().timeIntervalSince1970
            guard await supervisor.accept(.stop, for: id) == .accepted else { throw Failure(description: "gemini stop: Stop refused") }
            try await eventually("the stopped turn ended") { !supervisor.isRunning(id) && !outcomes(seen).isEmpty }
            let delay = entries().first { $0.kind == "cancel" }.map { $0.t - pressed }
            witness("stop reaches agy at once", (delay ?? 99) < 1 && outcomes(seen) == [.interrupted] && supervisor.qaHasIdleSession(id),
                    "session/cancel after \(seconds(delay)), outcomes \(outcomes(seen)), session kept \(supervisor.qaHasIdleSession(id))")
        }

        // 2. A Stop whose turn ends by itself never reaches the next turn.
        do {
            let (supervisor, id, seen, task, _) = try agent("next-turn")
            defer { supervisor.stopAll(); task.cancel() }
            guard supervisor.send("SHORT", to: id) else { throw Failure(description: "gemini stop: send refused") }
            try await eventually("the first turn started") { entries().contains { $0.kind == "prompt" } }
            let pressed = Date().timeIntervalSince1970
            guard await supervisor.accept(.stop, for: id) == .accepted else { throw Failure(description: "gemini stop: Stop refused") }
            try await eventually("the first turn ended by itself") { !supervisor.isRunning(id) }
            guard supervisor.send("LONG", to: id) else { throw Failure(description: "gemini stop: second send refused") }
            try await eventually("the second turn ended") { !supervisor.isRunning(id) && outcomes(seen).count == 2 }
            let hits = entries().filter { $0.kind == "cancel" && $0.turn == "LONG" }
            witness("stop never reaches the next turn", hits.isEmpty && outcomes(seen).last == .completed,
                    "cancels in the next turn \(hits.map { seconds($0.t - pressed) }), its outcome \(outcomes(seen).last.map { "\($0)" } ?? "none")")
        }

        // 2b. The supervisor's half, on any harness: a Stop whose run ends before
        //     its turn could be interrupted is dropped with that run, though the
        //     same runner is live again within the wait.
        do {
            let store = root.appendingPathComponent("run-over", isDirectory: true)
            let runner = ReusedRunner()
            let supervisor = AgentSupervisor(store: AgentStore(applicationSupportDirectory: store), makeRunner: { _ in runner })
            defer { supervisor.stopAll() }
            let id = supervisor.spawn(role: nil, prompt: nil, cwd: work, harness: .claudeCode,
                                      model: "anthropic/claude-opus-5-5", thinking: "low")
            guard supervisor.send("first", to: id) else { throw Failure(description: "gemini stop: send refused") }
            try await eventually("the first scripted run began") { runner.runs == 1 }
            guard await supervisor.accept(.stop, for: id) == .accepted else { throw Failure(description: "gemini stop: Stop refused") }
            try await eventually("the first scripted run ended") { !supervisor.isRunning(id) }
            guard supervisor.send("second", to: id) else { throw Failure(description: "gemini stop: second send refused") }
            try await eventually("the second scripted run ended") { runner.runs == 2 && !supervisor.isRunning(id) }
            witness("stop is dropped with its run", runner.interrupts == 0, "interrupts in the next run \(runner.interrupts)")
        }

        // 3. Stop while agy is still opening the session waits for the prompt,
        //    then cancels that turn at once.
        do {
            setenv("AGY_FAKE_SLOW_NEW", "1", 1)
            defer { unsetenv("AGY_FAKE_SLOW_NEW") }
            let (supervisor, id, seen, task, _) = try agent("starting")
            defer { supervisor.stopAll(); task.cancel() }
            guard supervisor.send("LONG", to: id) else { throw Failure(description: "gemini stop: send refused") }
            try await eventually("agy is opening the session") { entries().contains { $0.kind == "opening" } }
            guard await supervisor.accept(.stop, for: id) == .accepted else { throw Failure(description: "gemini stop: Stop refused") }
            try await eventually("the stopped turn ended") { !supervisor.isRunning(id) && !outcomes(seen).isEmpty }
            let all = entries()
            let prompt = all.first { $0.kind == "prompt" }?.t
            let cancel = all.first { $0.kind == "cancel" }
            let delay = prompt.flatMap { start in cancel.map { $0.t - start } }
            witness("stop while starting", delay.map { $0 >= 0 && $0 < 1 } == true && cancel?.turn == "LONG" && outcomes(seen) == [.interrupted],
                    "session/cancel \(seconds(delay)) after the prompt, outcomes \(outcomes(seen))")
        }

        // 3b. agy hangs: it never reads again and never exits, so the first Stop's
        //     cancel blocks in a full pipe. The second Stop still kills it.
        do {
            try? fm.removeItem(at: log)
            let made = MadeRunner()
            let store = root.appendingPathComponent("hung", isDirectory: true)
            let supervisor = AgentSupervisor(store: AgentStore(applicationSupportDirectory: store), makeRunner: {
                let runner = AgentSupervisor.productionRunner(for: $0, hostInstructions: HostLaunchInstructions(sources: []))
                made.set(runner as? AgentSteeringRunning)
                return runner
            })
            let id = supervisor.spawn(role: nil, prompt: nil, cwd: work, harness: .gemini,
                                      model: "google/gemini-4-hydrogen-low", thinking: "")
            guard supervisor.send("HANG", to: id) else { throw Failure(description: "gemini stop: send refused") }
            var cancel: (() throws -> Void)?
            try await eventually("agy hung with a live turn") {
                cancel = cancel ?? made.runner?.liveTurnInterrupt()
                return cancel != nil && entries().contains { $0.kind == "hang" }
            }
            guard let cancel, let pid = entries().first(where: { $0.kind == "hang" })?.turn.flatMap({ pid_t($0) }), pid > 1
            else { throw Failure(description: "gemini stop: the hung agy gave no pid") }
            let fill = PipeFill(cancel)
            var last = -1
            var still = 0
            try await eventually("the pipe filled") {
                let now = fill.written
                still = now == last && now > 0 ? still + 1 : 0
                last = now
                return still >= 50
            }
            guard await supervisor.accept(.stop, for: id) == .accepted else { throw Failure(description: "gemini stop: Stop refused") }
            try await Task.sleep(for: .milliseconds(200))
            let aliveBetween = kill(pid, 0) == 0
            // Off the main thread, which a stuck Stop blocks. Gives up at 6 s and
            // kills the fake itself, so a red run still ends.
            let pressed = Date()
            let gone = Task.detached { () -> Double? in
                while Date().timeIntervalSince(pressed) < 6 {
                    if kill(pid, 0) != 0 { return Date().timeIntervalSince(pressed) }
                    usleep(5_000)
                }
                kill(pid, SIGKILL)
                return nil
            }
            let second = await supervisor.accept(.stop, for: id)
            let returned = Date().timeIntervalSince(pressed)
            let died = await gone.value
            supervisor.stopAll()
            witness("second stop kills a hung agy", aliveBetween && second == .accepted && (died ?? 99) < 1 && returned < 1,
                    "\(last) cancels filled the pipe, alive after the first Stop \(aliveBetween), gone \(seconds(died)) after the second, which held the main thread \(seconds(returned))")
        }

        // 4. agy no longer has the stored session: the fresh one says so in the
        //    transcript, once, and the turn still runs.
        do {
            let (first, id, seen, task, store) = try agent("missing-session")
            guard first.send("QUICK", to: id) else { throw Failure(description: "gemini stop: send refused") }
            try await eventually("the first turn ended") { !first.isRunning(id) && !outcomes(seen).isEmpty }
            let stored = first.records[id]?.providerSessionId
            first.stopAll(); task.cancel()
            let restored = makeSupervisor(store)
            restored.restore()
            defer { restored.stopAll() }
            let again = Seen()
            let stream = restored.events(for: id)
            let secondTask = Task { @MainActor in for await event in stream { again.events.append(event) } }
            defer { secondTask.cancel() }
            func notices(_ seen: Seen) -> Int {
                seen.events.filter {
                    if case let .itemStarted(_, _, .error, title) = $0 { return title?.contains("fresh") == true }
                    return false
                }.count
            }
            // The tile the user watches: its status line while the notice's turn runs.
            let tile = ManagedAgentTileNSView(tile: Tile(
                id: UUID(), kind: .managedAgent, title: "lost-session",
                frame: TileFrame(x: 0, y: 0, width: 540, height: 520),
                zPosition: .fromLegacyRank(1), runtimeRef: nil,
                metadata: TileMetadata(launchProfileId: "managed")))
            tile.frame = NSRect(x: 0, y: 0, width: 540, height: 520)
            let window = NSWindow(contentRect: tile.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = tile
            window.orderFrontOffscreenForChecks()
            defer { window.orderOut(nil) }
            tile.bindV2ComposerState(draftStore: AgentComposerDraftStore(applicationSupportDirectory: store, debounceInterval: 0),
                                     promptHistory: AgentPromptHistory())
            tile.attach(agentID: id, supervisor: restored)
            var statuses: [String] = []
            for (turn, prompt) in [(1, "SHORT"), (2, "QUICK")] {
                guard restored.send(prompt, to: id) else { throw Failure(description: "gemini stop: restored send refused") }
                if turn == 1 {
                    try await eventually("the notice's turn showed its notice") { notices(again) == 1 }
                    while restored.isRunning(id) {
                        tile.qaRefreshThinkingIndicatorForChecks()
                        statuses.append("\(tile.qaTailStatusText) | \(String(describing: restored.turnSnapshot(for: id)?.state))")
                        try await Task.sleep(for: .milliseconds(50))
                    }
                }
                try await eventually("restored turn \(turn) ended") { !restored.isRunning(id) && outcomes(again).count == turn }
            }
            let failedShown = statuses.filter { $0.localizedCaseInsensitiveContains("fail") }
            witness("lost-session notice does not read as failed", statuses.count >= 5 && failedShown.isEmpty,
                    "\(statuses.count) readings while the turn ran, failed in \(Set(failedShown).sorted())")
            let models = entries().filter { $0.kind == "model" }.compactMap(\.turn)
            witness("agy gets the catalogue id without google/", !models.isEmpty && models.allSatisfy { $0 == "gemini-4-hydrogen-low" },
                    "set_model sent \(models)")
            let replaced = restored.records[id]?.providerSessionId
            witness("missing session notice",
                    stored != nil && replaced != nil && stored != replaced && notices(seen) == 0 && notices(again) == 1
                        && outcomes(again) == [.completed, .completed],
                    "session \(stored ?? "nil") then \(replaced ?? "nil"), notices \(notices(seen)) then \(notices(again)), outcomes \(outcomes(again))")
        }
        if !red.isEmpty { throw Failure(description: "gemini stop: red: \(red.joined(separator: ", "))") }
    }

    private final class MadeRunner: @unchecked Sendable {
        private let lock = NSLock()
        private var made: AgentSteeringRunning?
        var runner: AgentSteeringRunning? { lock.withLock { made } }
        func set(_ runner: AgentSteeringRunning?) { lock.withLock { made = runner } }
    }

    /// Writes cancels on its own thread until one fails; the count stands still
    /// once the pipe is full and a write blocks.
    private final class PipeFill: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var written: Int { lock.withLock { count } }
        init(_ cancel: @escaping () throws -> Void) {
            let thread = Thread { [self] in
                while (try? cancel()) != nil, written < 20_000 { lock.withLock { count += 1 } }
            }
            thread.start()
        }
    }

    /// One session for both runs. The first never becomes interruptible and ends
    /// by itself after 0.5 s; the second is live for a second.
    private final class ReusedRunner: AgentSteeringRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var begun = 0
        private var live = false
        private var interrupted = 0
        var runs: Int { lock.withLock { begun } }
        var interrupts: Int { lock.withLock { interrupted } }
        var acceptsSteerNow: Bool { lock.withLock { live } }
        var hasBackgroundWork: Bool { false }
        var keepsSessionAliveBetweenTurns: Bool { true }
        var canAcceptAnotherTurn: Bool { true }
        var commandCapabilities: AgentSessionCommandCapabilities { ScriptedAgentRunner(script: []).commandCapabilities }
        func steer(_ prompt: AgentPrompt, id: UUID) throws { throw AgentSteerNotAccepted("check") }
        func observeSteerDispositions(_ handler: @escaping @Sendable (UUID, AgentSteerDisposition) -> Void) {}
        func interrupt() throws { lock.withLock { interrupted += 1 } }
        func run(prompt: AgentPrompt, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) throws {
            let turn = lock.withLock { begun += 1; live = begun == 2; return begun }
            onEvent(.turnStarted(threadId: "provider", turnId: "\(turn)"))
            Thread.sleep(forTimeInterval: turn == 1 ? 0.5 : 1)
            lock.withLock { live = false }
            onEvent(.turnCompleted(threadId: "provider", turnId: "\(turn)", outcome: .completed, errorMessage: nil))
        }
        func stop() {}
        func observeSpawnRequests(_ handler: @escaping @Sendable (SpawnRequest) -> Void) {}
        func observeRuntimeObservations(_ handler: @escaping @Sendable (AgentRuntimeObservation) -> Void) {}
    }

    /// LONG streams for 8 seconds or until cancelled. SHORT ends by itself after
    /// a second, whatever it is told. QUICK ends at once. HANG never reads again
    /// and never exits. No session survives
    /// the process, and resume and load answer as agy does for a missing one.
    private static func installFake(in bin: URL, log: URL) throws {
        let script = """
        #!/usr/bin/env python3
        import json, os, sys, threading, time, uuid
        if sys.argv[1:2] != ["acp"]:
            sys.exit(2)
        lock = threading.Lock()
        active = {"text": None, "cancel": threading.Event()}
        def send(obj):
            with lock:
                print(json.dumps(obj), flush=True)
        def note(kind, turn=None):
            with lock:
                with open(\(String(reflecting: log.path)), "a") as f:
                    f.write(json.dumps({"t": time.time(), "kind": kind, "turn": turn}) + "\\n")
        def run(mid, sid, text):
            cancel = active["cancel"]
            end = time.time() + {"LONG": 8, "SHORT": 1}.get(text, 0)
            reason = "end_turn"
            while time.time() < end:
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "x"}}}})
                if cancel.wait(0.05) and text == "LONG":
                    reason = "cancelled"
                    break
                if cancel.is_set():
                    time.sleep(0.05)
            note("end", text)
            active["text"] = None
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": reason}})
        for raw in sys.stdin:
            msg = json.loads(raw)
            mid, method, params = msg.get("id"), msg.get("method"), msg.get("params") or {}
            if method == "session/new":
                note("opening")
                if os.environ.get("AGY_FAKE_SLOW_NEW"):
                    time.sleep(1)
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": str(uuid.uuid4())}})
            elif method == "session/resume":
                send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32603, "message": "Failed to read session x; retry, or load it with session/load"}})
            elif method == "session/load":
                send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32002, "message": "Session not found: x"}})
            elif method == "session/cancel":
                note("cancel", active["text"])
                active["cancel"].set()
            elif method == "session/prompt":
                text = "".join(b.get("text", "") for b in params.get("prompt", []))
                text = next((t for t in ("LONG", "SHORT", "QUICK", "HANG") if t in text), "QUICK")
                if text == "HANG":
                    note("hang", str(os.getpid()))
                    while True:
                        time.sleep(60)
                active["text"] = text
                active["cancel"] = threading.Event()
                note("prompt", text)
                threading.Thread(target=run, args=(mid, params.get("sessionId"), text), daemon=True).start()
            elif method == "session/set_model":
                note("model", params.get("modelId"))
                send({"jsonrpc": "2.0", "id": mid, "result": {}})
            elif mid is not None:
                send({"jsonrpc": "2.0", "id": mid, "result": {}})
        """
        let fake = bin.appendingPathComponent("agy")
        try script.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    }
}
