import AppKit
import ContinuumRevivedAgentContent
import ContinuumRevivedCore
import Foundation

/// `--gesture-replay-parity-check`: an agent nobody can see works through a turn
/// while the camera moves, and the turn ends mid-gesture.
///
/// One event stream goes through the real supervisor three ways: never held, held
/// whole until the turn end (the behaviour before the catch-up), and held with the
/// catch-up. The live transcript, the status, the tool details and the archive on
/// disk must be identical, for each way a turn ends. Only wall-clock stamps and
/// mutation counters are left out: they follow when an event was applied, and
/// differ between two runs of one arm as well.
///
/// The catch-up arm's turn end must also find a short backlog. RED without the
/// catch-up (the whole backlog replays there), and RED on content if a slice takes
/// events in any order but arrival.
@MainActor
enum GestureReplayParityChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private enum Arm: String, CaseIterable { case immediate, heldWhole, catchUp }

    /// Events between two pauses: the most the catch-up may leave to a boundary.
    private static let burst = 12

    private static func stream(thread: String, ending: [AgentRuntimeEvent]) -> [AgentRuntimeEvent] {
        let turn = "turn-1"
        var events: [AgentRuntimeEvent] = [.turnStarted(threadId: thread, turnId: turn)]
        for step in 0..<24 {
            events.append(.contentDelta(threadId: thread, turnId: turn, streamKind: .reasoning, delta: "**Step \(step)**"))
            events.append(.contentDelta(threadId: thread, turnId: turn, streamKind: .assistant, delta: "\n\n- item \(step) with `co"))
            events.append(.contentDelta(threadId: thread, turnId: turn, streamKind: .assistant, delta: "de` and **bold \(step)**\n\n```swift\nlet a = \(step)\n"))
            events.append(.contentDelta(threadId: thread, turnId: turn, streamKind: .assistant, delta: "```\n"))
            events.append(.itemStarted(threadId: thread, itemId: "tool-\(step)", kind: step % 3 == 0 ? .fileChange : .commandExecution, title: "Run \(step)"))
            events.append(.contentDelta(threadId: thread, turnId: turn, streamKind: .commandOutput, delta: "out \(step)\n"))
            events.append(.itemCompleted(threadId: thread, itemId: "tool-\(step)", kind: step % 3 == 0 ? .fileChange : .commandExecution,
                                         status: step % 5 == 4 ? .failed : .completed))
            if step % 6 == 2 {
                events.append(.tokenUsageUpdated(threadId: thread, snapshot: .init(inputTokens: 100 * step, outputTokens: step, totalCostUsd: nil)))
            }
            if step == 11 {
                // Compaction as both shapes providers send: a held item and an unheld lifecycle event.
                events.append(.itemStarted(threadId: thread, itemId: "compact", kind: .compaction, title: nil))
                events.append(.itemCompleted(threadId: thread, itemId: "compact", kind: .compaction, status: .completed))
            }
            if step == 13 {
                for phase in [AgentCompactionPhase.running, .succeeded] {
                    events.append(.compactionChanged(threadId: thread, event: .init(
                        boundaryID: "boundary-1", phase: phase, trigger: .providerAutomatic, provider: "fixture",
                        observedAt: Date(timeIntervalSince1970: 1_000))))
                }
            }
        }
        events.append(.contentDelta(threadId: thread, turnId: turn, streamKind: .assistant, delta: "Final answer, "))
        events.append(.contentDelta(threadId: thread, turnId: turn, streamKind: .assistant, delta: "**done**."))
        return events + ending
    }

    private static func normalized(_ value: some Encodable, id: AgentID) throws -> String {
        let clocks: Set<String> = ["revision", "version", "createdAt", "finishedAt", "startedAt", "completedAt"]
        func strip(_ any: Any) -> Any {
            if let map = any as? [String: Any] {
                return map.filter { !clocks.contains($0.key) }.mapValues(strip)
            }
            return (any as? [Any])?.map(strip) ?? any
        }
        let object = strip(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)))
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted])
        // A row id can carry its thread id in base64.
        let thread = Data(AgentSupervisor.threadId(for: id).utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: thread, with: "THREAD")
            .replacingOccurrences(of: id.rawValue.uuidString, with: "AGENT", options: .caseInsensitive)
    }

    private static func play(_ arm: Arm, ending: (String) -> [AgentRuntimeEvent], swapping: Bool = false) async throws
        -> (state: [String: String], replay: AgentSupervisor.GestureReplayTally) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gesture-replay-parity-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let transcripts = AgentTranscriptStore(root: root.appendingPathComponent("transcripts"))
        let supervisor = AgentSupervisor(store: AgentStore(applicationSupportDirectory: root),
                                         makeRunner: { _ in ScriptedAgentRunner(script: [], holdUntilStopped: true) },
                                         transcriptStore: transcripts)
        defer { supervisor.stopAll() }
        supervisor.gestureCatchUpEnabled = arm == .catchUp
        let governor = FrameGovernor.shared
        governor.qaReset()
        // An empty canvas: no agent has a tile on screen.
        let canvas = CanvasNSView(canvasState: CanvasState(
            viewport: CanvasViewport(x: 0, y: 0, zoom: 1), tiles: [], groups: [], lastActiveTileId: nil))
        governor.adopt(canvas: canvas)
        governor.isEnabled = arm != .immediate
        governor.qaSetInteraction { true }
        defer { governor.qaSetInteraction(nil); governor.qaReset(); governor.isEnabled = true }

        let config = AgentModelConfig.resolvedFromDefaults()
        let id = supervisor.spawn(role: nil, prompt: nil, cwd: root, model: config.model, thinking: config.thinking)
        var events = stream(thread: AgentSupervisor.threadId(for: id), ending: ending(AgentSupervisor.threadId(for: id)))
        if swapping { events.swapAt(2, 3) }
        for (index, event) in events.enumerated() {
            supervisor.qaDeliver(event, to: id)
            guard index % burst == burst - 1, index < events.count - 2 else { continue }
            // Let the slices run; only the catch-up arm's backlog goes down.
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            repeat { try? await Task.sleep(for: .milliseconds(20)) }
            while arm == .catchUp && supervisor.qaGestureBacklog(for: id) > 0 && ProcessInfo.processInfo.systemUptime < deadline
        }
        // Read before anything else flushes: the turn end itself must have landed it all.
        let live = AgentDocument(entries: supervisor.qaUnflushedTranscriptEntries(for: id))
        let replay = supervisor.qaGestureReplay
        var state = ["live transcript": try normalized(live, id: id)]
        state["status"] = "\(String(describing: supervisor.presenceRowStatus(for: id)))"
        state["final text"] = supervisor.finalAssistantText(for: id) ?? "nil"
        if let capture = supervisor.qaSharedTranscriptToolDetail(for: id) {
            await capture.qaWaitForRefresh()
            let presentation = capture.presentation
            state["tool details"] = live.entries.compactMap { entry in
                presentation.identityByEntryID[entry.id].map {
                    "\(entry.id.rawValue) \($0.providerItemID.rawValue) \(String(describing: presentation.details[$0]?.status))"
                }
            }.joined(separator: "\n").replacingOccurrences(of: id.rawValue.uuidString, with: "AGENT", options: .caseInsensitive)
        }
        await supervisor.qaWaitForTranscriptPersistence(for: id)
        guard let saved = try await transcripts.load(agentID: id, sessionID: AgentTranscriptStore.canonicalSessionID(for: id)) else {
            throw Failure(description: "\(arm.rawValue): the turn end saved no archive")
        }
        state["saved archive"] = try normalized(saved, id: id)
        return (state, replay)
    }

    /// Quit while the camera is still moving. The agent's last save has landed;
    /// then it streams while hidden, its events held (`catchUp` false) or applied
    /// by the catch-up without a save (`catchUp` true). Quit takes the steps
    /// `applicationShouldTerminate` takes: wait only if saves are pending, then
    /// `finishTranscriptSavesForQuit`. The disk is read at once, as an exiting
    /// process would leave it.
    private static func quitMidGesture(catchUp: Bool) async throws -> String {
        let arm = catchUp ? "quit after the catch-up" : "quit with events held"
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gesture-quit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let transcripts = AgentTranscriptStore(root: root.appendingPathComponent("transcripts"))
        let supervisor = AgentSupervisor(store: AgentStore(applicationSupportDirectory: root),
                                         makeRunner: { _ in ScriptedAgentRunner(script: [], holdUntilStopped: true) },
                                         transcriptStore: transcripts)
        defer { supervisor.stopAll() }
        supervisor.gestureCatchUpEnabled = catchUp
        let governor = FrameGovernor.shared
        governor.qaReset()
        let canvas = CanvasNSView(canvasState: CanvasState(
            viewport: CanvasViewport(x: 0, y: 0, zoom: 1), tiles: [], groups: [], lastActiveTileId: nil))
        governor.adopt(canvas: canvas)
        governor.isEnabled = true
        let panning = PanFlag()
        governor.qaSetInteraction { panning.on }
        defer { governor.qaSetInteraction(nil); governor.qaReset(); governor.isEnabled = true }

        let config = AgentModelConfig.resolvedFromDefaults()
        let id = supervisor.spawn(role: nil, prompt: nil, cwd: root, model: config.model, thinking: config.thinking)
        let thread = AgentSupervisor.threadId(for: id)
        supervisor.qaDeliver(.turnStarted(threadId: thread, turnId: "turn-1"), to: id)
        supervisor.qaDeliver(.contentDelta(threadId: thread, turnId: "turn-1", streamKind: .assistant, delta: "before the pan. "), to: id)
        let saved = Date().addingTimeInterval(6)
        while Date() < saved, !(await supervisor.qaSavedTranscriptContains("before the pan", for: id)) {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard await supervisor.qaSavedTranscriptContains("before the pan", for: id) else {
            throw Failure(description: "\(arm): the text before the pan never saved")
        }
        await supervisor.qaWaitForTranscriptPersistence(for: id)
        panning.on = true
        for step in 0..<40 {
            supervisor.qaDeliver(.contentDelta(threadId: thread, turnId: "turn-1", streamKind: .assistant, delta: "during the pan \(step). "), to: id)
        }
        let held = supervisor.qaGestureBacklog(for: id)
        if catchUp {
            let drained = Date().addingTimeInterval(5)
            while Date() < drained, supervisor.qaGestureBacklog(for: id) > 0 { try await Task.sleep(for: .milliseconds(20)) }
        }
        guard held > 0, supervisor.qaGestureBacklog(for: id) == (catchUp ? 0 : held) else {
            throw Failure(description: "\(arm): positive control: \(held) held, \(supervisor.qaGestureBacklog(for: id)) left")
        }
        // Still panning when quit lands.
        if supervisor.hasTranscriptSavesPending { _ = await supervisor.finishTranscriptSavesForQuit() }
        guard await supervisor.qaSavedTranscriptContains("during the pan 39", for: id) else {
            throw Failure(description: "\(arm): text streamed during the pan was not on disk when quit returned")
        }
        return "\(arm): all \(held) events on disk at quit"
    }

    private final class PanFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var on: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private static func firstDifference(_ a: [String: String], _ b: [String: String]) -> String? {
        for key in Set(a.keys).union(b.keys).sorted() where a[key] != b[key] {
            let x = (a[key] ?? "missing").components(separatedBy: "\n"), y = (b[key] ?? "missing").components(separatedBy: "\n")
            let at = zip(x, y).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(x.count, y.count)
            return "\(key), line \(at): \(x.dropFirst(at).first ?? "end") / \(y.dropFirst(at).first ?? "end")"
        }
        return nil
    }

    static func run() async throws {
        let endings: [(String, (String) -> [AgentRuntimeEvent])] = [
            ("completed", { [.turnCompleted(threadId: $0, turnId: "turn-1", outcome: .completed, errorMessage: nil)] }),
            ("failed", { [.turnCompleted(threadId: $0, turnId: "turn-1", outcome: .failed, errorMessage: "provider refused")] }),
            ("interrupted", { [.turnCompleted(threadId: $0, turnId: "turn-1", outcome: .interrupted, errorMessage: nil)] }),
            ("runtime error", { [.runtimeError(threadId: $0, message: "lost the process")] }),
            ("stopped", { _ in [.sessionStateChanged(.stopped)] }),
        ]
        for (name, ending) in endings {
            let reference = try await play(.immediate, ending: ending)
            let whole = try await play(.heldWhole, ending: ending)
            let paced = try await play(.catchUp, ending: ending)
            guard reference.replay.flushEvents == 0, whole.replay.sliceEvents == 0, whole.replay.largestFlush > 4 * burst,
                  reference.state["live transcript"]?.contains("tool-23") == true else {
                throw Failure(description: "\(name): positive control: never-held \(reference.replay), held whole \(whole.replay)")
            }
            if let difference = firstDifference(reference.state, whole.state) {
                throw Failure(description: "\(name): held whole differs from never held in \(difference)")
            }
            if let difference = firstDifference(whole.state, paced.state) {
                throw Failure(description: "\(name): the catch-up differs from held whole in \(difference)")
            }
            print("[gesture-replay-parity] \(name): identical; largest replay by a boundary \(whole.replay.largestFlush) events held whole, \(paced.replay.largestFlush) with the catch-up")
            guard paced.replay.sliceEvents > 0, paced.replay.largestFlush <= burst else {
                throw Failure(description: "\(name): a boundary still replayed \(paced.replay.largestFlush) held events (slices applied \(paced.replay.sliceEvents))")
            }
        }
        // The comparison can see order: two neighbouring chunks swapped must differ.
        let reference = try await play(.immediate, ending: endings[0].1)
        let swapped = try await play(.immediate, ending: endings[0].1, swapping: true)
        guard firstDifference(reference.state, swapped.state) != nil else {
            throw Failure(description: "anti-teeth: two swapped chunks compared equal")
        }
        for catchUp in [false, true] { print("[gesture-replay-parity] \(try await quitMidGesture(catchUp: catchUp))") }
        print("[gesture-replay-parity] PASS")
    }
}
