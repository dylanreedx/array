import AppKit
import ContinuumRevivedCore
import Foundation

/// `--unloaded-zone-paths-check` — every way of reaching a tile that lives in a
/// zone below the live tier resolves through the persisted model and the one
/// reveal or hydration choke point, instead of looking up a live view and giving
/// up.
///
/// Each scenario boots through `mountWorkspaceSceneAtBoot` (via
/// `WorkspaceAPIChecks.makeFixture`) with the target zone unloaded, and asserts
/// outcomes: where the camera is, what holds focus, what the saved draft says,
/// how many views a click built, how many tmux round trips blocked the main
/// thread. Palette Return goes through the production key handler; the board
/// hand-off goes through the production post-commit sync. The subagent chip is
/// the production `onRevealAgent` binding that `wireManagedAgentTile` installs
/// (the chip's own pixel hit-test is covered by the transcript checks).
@MainActor
enum UnloadedZonePathsChecks {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func run() throws -> String {
        guard ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] != nil,
              Bundle.main.bundleIdentifier != AppChannel.prodBundleIdentifier else {
            throw Failure(description: "unloaded-zone-paths requires isolated CONTINUUM_APP_SUPPORT and a dev binary")
        }
        AgentModelCatalog.shared.resetForQA(snapshot: .init(
            harness: .pi, readiness: .ready, models: [WorkspaceAgentReportChecks.model],
            displayNames: [WorkspaceAgentReportChecks.model: "Fixture"],
            contextWindows: [WorkspaceAgentReportChecks.model: 200_000]))
        var report: [String] = []
        var failures: [String] = []
        let scenarios: [(String, () throws -> [String])] = [
            ("reach and board", reachAndBoard),
            ("workspace switch", { try workspaceSwitch(awayMidPacing: false) }),
            ("switch away mid-pacing", { try workspaceSwitch(awayMidPacing: true) }),
            ("spawn into an unloaded zone", spawnIntoUnloadedZone),
        ]
        for (label, scenario) in scenarios {
            do { report += try scenario() }
            catch { failures.append("[\(label)] \(error)") }
        }
        guard failures.isEmpty else {
            throw Failure(description: "unloaded-zone-paths: \(failures.count) failing:\n  "
                + failures.joined(separator: "\n  ") + "\n" + report.joined(separator: "\n"))
        }
        return report.joined(separator: "\n")
    }

    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
    }

    private static func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private static func pump(until predicate: () -> Bool, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline { spin(0.01) }
        return predicate()
    }

    private static let dormantZone = UUID(uuidString: "00000000-0000-0000-0000-0000000CA108")!

    // MARK: - H2, H3, H5, H6, H7

    /// One freshly booted scene per item, each with the target zone unloaded.
    @MainActor private final class Scene {
        let f: WorkspaceAPIChecks.Fixture
        let window: KeyWindow
        let jumpNote: UUID
        let jumpTitle: String
        let dormantAgent: AgentID
        let hostAgent: AgentID
        let hostView: ManagedAgentTileNSView
        let away = CanvasViewport(x: -40_000, y: -40_000, zoom: 0.5)

        init(settings: QAIsolatedDefaults) throws {
            let jumpNote = UUID()
            let jumpTitle = "Unloaded jump note"
            let f = try WorkspaceAPIChecks.makeFixture(settings: settings, beforeMount: { _, root in
                let store = ProjectStore(projectRoot: root.appendingPathComponent("Pb"))
                var canvas = try store.loadCanvas()
                var note = Tile(id: jumpNote, kind: .note, title: jumpTitle,
                                frame: TileFrame(x: 9400, y: 9040, width: 220, height: 140),
                                zPosition: .fromLegacyRank(5), runtimeRef: nil, metadata: TileMetadata(noteId: jumpNote))
                note.zoneId = UnloadedZonePathsChecks.dormantZone
                canvas.tiles.append(note)
                try store.saveCanvas(canvas)
            }, hiddenBKind: .managedAgent)
            f.canvas.navigationFlightOverrideForQA = false
            let supervisor = f.delegate.qaAgentSupervisor
            let dormantAgent = supervisor.spawn(
                role: nil, prompt: nil, cwd: f.pbRoot, harness: .pi,
                model: WorkspaceAgentReportChecks.model, thinking: "high",
                projectId: f.projectPb, projectRoot: f.pbRoot, tileId: f.hiddenB)
            _ = supervisor.rename(agentID: dormantAgent, to: "Unloaded board agent")
            // A live agent tile in zoneB, wired the way production wires one: it
            // hosts the subagent chip.
            let hostTile = UUID()
            let hostAgent = supervisor.spawn(
                role: nil, prompt: nil, cwd: f.pbRoot, harness: .pi,
                model: WorkspaceAgentReportChecks.model, thinking: "high",
                projectId: f.projectPb, projectRoot: f.pbRoot, tileId: hostTile)
            let hostRecord = Tile(
                id: hostTile, kind: .managedAgent, title: "Chip host",
                frame: TileFrame(x: 3040, y: 1100, width: 480, height: 420),
                zPosition: .fromLegacyRank(6), runtimeRef: nil, metadata: TileMetadata(launchProfileId: "managed"))
            let hostView = ManagedAgentTileNSView(tile: hostRecord)
            hostView.attach(agentID: hostAgent, supervisor: supervisor)
            f.canvas.installProjectTile(tileView: hostView, for: hostRecord, targetZoneId: f.zoneB)
            f.delegate.wireManagedAgentTile(hostTile, agentID: hostAgent)
            let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = f.canvas
            window.orderFrontOffscreenForChecks()
            window.makeKey()
            f.delegate.qaAttachWindowForOfflineCheck(window)
            self.f = f; self.window = window; self.jumpNote = jumpNote; self.jumpTitle = jumpTitle
            self.dormantAgent = dormantAgent; self.hostAgent = hostAgent; self.hostView = hostView
            UnloadedZonePathsChecks.spin(0.3)
            f.canvas.setViewport(away)
            _ = f.delegate.qaFocusBroker.enterScope(.canvas, reason: .userClick)
            UnloadedZonePathsChecks.spin(0.2)
        }

        func tearDown() { window.orderOut(nil); f.tearDown() }

        func requireUnloaded(_ label: String) throws {
            guard f.canvas.installedZonePlacement(for: f.zoneB2) == nil,
                  f.canvas.tileView(for: f.hiddenB) == nil, f.canvas.tileView(for: jumpNote) == nil else {
                throw Failure(description: "\(label): precondition: the target zone already has a layer or view")
            }
        }

        func requireLanded(_ label: String, on tile: UUID) throws {
            UnloadedZonePathsChecks.spin(0.3)
            guard let target = f.canvas.framedViewportForTileJump(tile) else {
                throw Failure(description: "\(label): the tile has no reveal framing")
            }
            let camera = f.canvas.viewport
            guard abs(camera.x - target.x) < 1, abs(camera.y - target.y) < 1, abs(camera.zoom - target.zoom) < 0.001,
                  f.delegate.qaFocusBroker.activeSurface == .tile(tile) else {
                throw Failure(description: "\(label): did not land: camera \(camera), target \(target), focus \(String(describing: f.delegate.qaFocusBroker.activeSurface))")
            }
        }
    }

    private static func withScene(_ body: (Scene) throws -> String) throws -> String {
        guard let settings = QAIsolatedDefaults(isolatedSuiteName: "array.qa.unloaded-zone-paths.\(UUID().uuidString)") else {
            throw Failure(description: "no isolated defaults suite")
        }
        defer { settings.removePersistentDomain(forName: settings.suiteDomainName) }
        let scene = try Scene(settings: settings)
        defer { scene.tearDown() }
        return try body(scene)
    }

    private static func reachAndBoard() throws -> [String] {
        var report: [String] = []
        // H2 — a subagent chip whose subagent sits in an unloaded zone.
        report.append(try withScene { s in
            try s.requireUnloaded("H2")
            guard let chip = s.hostView.onRevealAgent else {
                throw Failure(description: "H2: the production wiring left the chip unbound")
            }
            chip(s.dormantAgent, s.hostAgent)
            try s.requireLanded("H2 subagent chip", on: s.f.hiddenB)
            return "  H2: a subagent chip in an unloaded zone opens the subagent"
        })
        // H3 — Command Center "Jump to" lists a note in an unloaded zone and reveals it.
        report.append(try withScene { s in
            try s.requireUnloaded("H3")
            guard let palette = s.f.delegate.qaProfilePaletteAfterOpening(), palette.isVisible else {
                throw Failure(description: "H3: the production Command Center did not open")
            }
            palette.typeForQA(s.jumpTitle)
            guard palette.selectedDisplayNameForQA == "Jump to \(s.jumpTitle)" else {
                throw Failure(description: "H3: the saved note was absent from Jump to: \(palette.filteredDisplayNamesForQA)")
            }
            guard palette.keyForQA(keyCode: 36), !palette.isVisible else {
                throw Failure(description: "H3: Return did not reveal the selected tile")
            }
            try s.requireLanded("H3 jump", on: s.jumpNote)
            return "  H3: Command Center lists and reveals a note in an unloaded zone"
        })
        report += try boardScenes()
        return report
    }

    private static func boardScenes() throws -> [String] {
        var report: [String] = []
        var itemFailures: [String] = []
        func softAppend(_ label: String, _ body: () throws -> String) {
            do { report.append(try body()) } catch { itemFailures.append("\(label): \(error)") }
        }
        // Shared between items: a board and a card in the agent's project.
        func makeCard(_ s: Scene, title: String = "Hand me over") throws -> (BoardRuntime, UUID, BoardCard) {
            guard let boardRuntime = s.f.api.boardRuntimeProvider(s.f.projectPb) else {
                throw Failure(description: "board: the production board provider has no runtime for the agent's project")
            }
            let boardID = UUID()
            guard let board = boardRuntime.createBoard(id: boardID, title: "Unloaded board") else {
                throw Failure(description: "board: could not create the board")
            }
            let cardID = UUID()
            _ = boardRuntime.apply(
                .createCard(id: cardID, columnId: board.orderedColumns[0].id, title: title, after: nil, before: nil),
                to: boardID)
            guard let card = boardRuntime.board(id: boardID)?.card(cardID) else {
                throw Failure(description: "board: could not create the card")
            }
            return (boardRuntime, boardID, card)
        }
        func savedDraft(_ s: Scene) -> ContinuumRevivedCore.AgentComposerDraft? {
            let drafts = s.f.delegate.qaAgentComposerDraftStore
            var result: ContinuumRevivedCore.AgentComposerDraft??
            let agent = s.dormantAgent
            Task { result = .some(await drafts.load(for: agent)) }
            _ = pump(until: { result != nil })
            return result ?? nil
        }
        func saveDraft(_ s: Scene, _ draft: ContinuumRevivedCore.AgentComposerDraft) {
            let drafts = s.f.delegate.qaAgentComposerDraftStore
            let agent = s.dormantAgent
            var done = false
            Task { await drafts.save(draft, for: agent); try? await drafts.flushReportingFailure(agentID: agent); done = true }
            _ = pump(until: { done })
        }
        let ownText = "my own words"
        // H5 and H6 — hand a card over, then take it back.
        report.append(try withScene { s in
            try s.requireUnloaded("H5")
            let (runtime, boardID, card) = try makeCard(s)
            saveDraft(s, ContinuumRevivedCore.AgentComposerDraft(text: ownText, selection: 0..<0, updatedAt: Date()))
            _ = runtime.apply(.setCardAssignees(id: card.id, agents: [s.dormantAgent]), to: boardID)
            guard pump(until: { savedDraft(s)?.taskContext?.cardID == card.id }, timeout: 5) else {
                throw Failure(description: "H5: a card handed to an agent in an unloaded zone left no task in its saved draft")
            }
            guard savedDraft(s)?.text == ownText else {
                throw Failure(description: "H5: staging the task replaced the agent's own draft text")
            }
            guard s.f.canvas.tileView(for: s.f.hiddenB) == nil else {
                throw Failure(description: "H5: a hand-off must not load the agent's zone")
            }
            _ = runtime.apply(.setCardAssignees(id: card.id, agents: []), to: boardID)
            guard pump(until: { savedDraft(s)?.taskContext == nil }, timeout: 5) else {
                throw Failure(description: "H6: unassigning left the old task in the saved draft, ready to send")
            }
            guard savedDraft(s)?.text == ownText else {
                throw Failure(description: "H6: unassigning removed the agent's own draft text")
            }
            return "  H5: a card handed to an agent in an unloaded zone is staged in its saved draft, unsent, without loading the zone\n  H6: unassigning clears that task from the saved draft and keeps the user's text"
        })
        // H7 — Prepare task on a card assigned to an agent in an unloaded zone.
        report.append(try withScene { s in
            try s.requireUnloaded("H7")
            let (runtime, boardID, card) = try makeCard(s)
            _ = runtime.apply(.setCardAssignees(id: card.id, agents: [s.dormantAgent]), to: boardID)
            _ = pump(until: { savedDraft(s)?.taskContext?.cardID == card.id }, timeout: 5)
            try s.requireUnloaded("H7")
            let kanban = KanbanTileNSView(tile: Tile(
                id: UUID(), kind: .kanban, title: "Board",
                frame: TileFrame(x: 0, y: 0, width: 600, height: 420),
                zPosition: .fromLegacyRank(0), runtimeRef: nil,
                metadata: { var metadata = TileMetadata(); metadata.boardId = boardID; return metadata }()),
                board: runtime.board(id: boardID) ?? Board.makeDefault(id: boardID, title: "x", now: Date()))
            runtime.attach(kanban, to: boardID)
            var prepared = false
            var prepareError: String?
            Task { @MainActor in prepareError = await kanban.onTaskPrepare?(card.id); prepared = true }
            guard pump(until: { prepared }) else { throw Failure(description: "H7: Prepare task never finished") }
            guard prepareError == nil else {
                throw Failure(description: "H7: Prepare task failed for an agent in an unloaded zone: \(prepareError ?? "")")
            }
            guard let agentView = s.f.canvas.tileView(for: s.f.hiddenB) as? ManagedAgentTileNSView,
                  agentView.qaPageZoomComposerView?.draft.taskContext?.cardID == card.id else {
                throw Failure(description: "H7: the prepared task is not in the revealed agent's composer")
            }
            return "  H7: Prepare task reveals the agent in an unloaded zone and stages the task in its composer"
        })
// Two cards to one agent in quick succession, the first slow to stage.
        softAppend("order") { try withScene { s in
            try s.requireUnloaded("order")
            let (runtime, boardID, cardA) = try makeCard(s, title: "Slow card A")
            let columnID = runtime.board(id: boardID)!.orderedColumns[0].id
            let cardBID = UUID()
            _ = runtime.apply(.createCard(id: cardBID, columnId: columnID, title: "Quick card B", after: nil, before: nil), to: boardID)
            saveDraft(s, ContinuumRevivedCore.AgentComposerDraft(text: ownText, selection: 0..<0, updatedAt: Date()))
            final class Calls: @unchecked Sendable { var count = 0 }
            let calls = Calls()
            UnloadedAgentBoardTask.beforeMergeForQA = { [calls] in
                calls.count += 1
                if calls.count == 1 { try? await Task.sleep(nanoseconds: 600_000_000) }
            }
            defer { UnloadedAgentBoardTask.beforeMergeForQA = nil }
            _ = runtime.apply(.setCardAssignees(id: cardA.id, agents: [s.dormantAgent]), to: boardID)
            _ = runtime.apply(.setCardAssignees(id: cardBID, agents: [s.dormantAgent]), to: boardID)
            guard pump(until: { calls.count >= 2 }, timeout: 5) else {
                throw Failure(description: "order: the second hand-off never staged")
            }
            spin(1.0)
            let saved = savedDraft(s)
            guard saved?.taskContext?.cardID == cardBID else {
                throw Failure(description: "order: the slow first card overwrote the newer one; the draft holds \(saved?.taskContext?.title ?? "nothing") instead of Quick card B")
            }
            guard saved?.text == ownText else { throw Failure(description: "order: staging replaced the agent's own text") }
            return "  order: two cards handed to one unloaded agent in quick succession leave the newer one, in order"
        } }
        // The user's own save lands while the hand-off is being staged.
        softAppend("text race") { try withScene { s in
            try s.requireUnloaded("text race")
            let (runtime, boardID, card) = try makeCard(s)
            saveDraft(s, ContinuumRevivedCore.AgentComposerDraft(text: ownText, selection: 0..<0, updatedAt: Date()))
            let drafts = s.f.delegate.qaAgentComposerDraftStore
            let agent = s.dormantAgent
            UnloadedAgentBoardTask.beforeMergeForQA = { @Sendable in
                await drafts.save(
                    ContinuumRevivedCore.AgentComposerDraft(text: "typed meanwhile", selection: 0..<0, updatedAt: Date()),
                    for: agent)
            }
            defer { UnloadedAgentBoardTask.beforeMergeForQA = nil }
            _ = runtime.apply(.setCardAssignees(id: card.id, agents: [s.dormantAgent]), to: boardID)
            guard pump(until: { savedDraft(s)?.taskContext?.cardID == card.id }, timeout: 5) else {
                throw Failure(description: "text race: the task never reached the saved draft")
            }
            guard savedDraft(s)?.text == "typed meanwhile" else {
                throw Failure(description: "text race: staging overwrote the text the user saved meanwhile with \"\(savedDraft(s)?.text ?? "")\"")
            }
            return "  text race: a save that lands mid-staging survives next to the staged task"
        } }
        // The agent's tile mounts while its draft is being written.
        softAppend("mount") { try withScene { s in
            try s.requireUnloaded("mount")
            let (runtime, boardID, card) = try makeCard(s)
            saveDraft(s, ContinuumRevivedCore.AgentComposerDraft(text: ownText, selection: 0..<0, updatedAt: Date()))
            let zone = dormantZone
            let tile = s.f.hiddenB
            let runtimeBox = s.f.runtime
            UnloadedAgentBoardTask.beforeMergeForQA = { @Sendable in
                await MainActor.run { runtimeBox.prepareTileForReveal(tile, inZone: zone) }
                // Let the mounted composer read the draft as it stands: no chip yet.
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            defer { UnloadedAgentBoardTask.beforeMergeForQA = nil }
            _ = runtime.apply(.setCardAssignees(id: card.id, agents: [s.dormantAgent]), to: boardID)
            guard pump(until: { (s.f.canvas.tileView(for: tile) as? ManagedAgentTileNSView) != nil }, timeout: 5) else {
                throw Failure(description: "mount: the tile never mounted")
            }
            let shown = pump(until: {
                (s.f.canvas.tileView(for: tile) as? ManagedAgentTileNSView)?.qaPageZoomComposerView?.draft.taskContext?.cardID == card.id
            }, timeout: 5)
            guard shown else {
                throw Failure(description: "mount: the tile that mounted during the write never learned of the task; its next save would drop it")
            }
            let view = s.f.canvas.tileView(for: tile) as? ManagedAgentTileNSView
            guard view?.qaPageZoomComposerView?.draft.text == ownText else {
                throw Failure(description: "mount: the mounted composer lost the agent's own text")
            }
            spin(0.5)
            let saved = savedDraft(s)
            guard saved?.taskContext?.cardID == card.id, saved?.text == ownText else {
                throw Failure(description: "mount: the saved draft lost the task or the text after the tile mounted (\(saved?.taskContext?.title ?? "no task"), \"\(saved?.text ?? "")\")")
            }
            return "  mount: a tile that mounts while its draft is written receives the card and keeps the user's text"
        } }
        if !itemFailures.isEmpty {
            throw Failure(description: itemFailures.joined(separator: "\n  "))
        }
        return report
    }

    // MARK: - H9

    /// Three live zones of twenty notes each in the target workspace.
    private static func workspaceSwitch(awayMidPacing: Bool) throws -> [String] {
        guard let settings = QAIsolatedDefaults(isolatedSuiteName: "array.qa.unloaded-zone-switch.\(UUID().uuidString)") else {
            throw Failure(description: "no isolated defaults suite")
        }
        defer { settings.removePersistentDomain(forName: settings.suiteDomainName) }
        let zones = (0..<3).map { UUID(uuidString: "00000000-0000-0000-0000-00000000D00\($0)")! }
        var noteIds: [UUID] = []
        var pcRoot: URL?
        let f = try WorkspaceAPIChecks.makeFixture(settings: settings, beforeMount: { _, root in
            pcRoot = root.appendingPathComponent("Pc")
            let store = ProjectStore(projectRoot: root.appendingPathComponent("Pc"))
            var canvas = try store.loadCanvas()
            canvas.tiles = []
            var placements: [ZonePlacement] = []
            for (zoneIndex, zone) in zones.enumerated() {
                let origin = ZonePoint(x: Double(zoneIndex) * 1_500, y: 0)
                placements.append(ZonePlacement(
                    zoneId: zone, projectId: UUID(uuidString: "00000000-0000-0000-0000-0000000CA105")!, origin: origin,
                    size: ZoneSize(width: 1_400, height: 1_000), color: "purple", collapsed: false, hydrationPolicy: .automatic))
                for index in 0..<20 {
                    let id = UUID()
                    noteIds.append(id)
                    var tile = Tile(id: id, kind: .note, title: "note \(zoneIndex)-\(index)",
                                    frame: TileFrame(x: origin.x + 40 + Double(index % 5) * 260,
                                                     y: origin.y + 40 + Double(index / 5) * 220, width: 240, height: 200),
                                    zPosition: .fromLegacyRank(index), runtimeRef: nil, metadata: TileMetadata(noteId: id))
                    tile.zoneId = zone
                    canvas.tiles.append(tile)
                }
            }
            try store.saveCanvas(canvas)
            let document = WorkspaceDocument(
                viewport: CanvasViewport(x: 0, y: 0, zoom: 0.25), zones: placements, zoneZOrder: zones,
                lastActiveZoneId: zones[0])
            try WorkspaceStore(
                workspaceId: UUID(uuidString: "00000000-0000-0000-0000-0000000CA102")!,
                applicationSupportDirectory: root.appendingPathComponent("AppSupport", isDirectory: true)).save(document)
        })
        defer { f.tearDown() }
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900),
                               styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = f.canvas
        window.orderFrontOffscreenForChecks()
        defer { window.orderOut(nil) }
        spin(0.3)

        ZoneHydrationStageClock.reset()
        ZoneHydrationStageClock.isRecording = true
        let start = ProcessInfo.processInfo.systemUptime
        try f.runtime.switchWorkspace(to: f.workspaceWB)
        let switchMs = (ProcessInfo.processInfo.systemUptime - start) * 1_000
        ZoneHydrationStageClock.isRecording = false
        let builtInSwitch = ZoneHydrationStageClock.stages.filter { $0.key.hasPrefix("view.") }.reduce(0) { $0 + $1.value.count }
        let mounted = zones.filter { f.canvas.installedZonePlacement(for: $0) != nil }.count
        func allReal() -> Bool {
            noteIds.allSatisfy { id in f.canvas.tileView(for: id).map { !($0 is DescriptorTileNSView) } ?? false }
        }
        var failures: [String] = []
        func isReal(_ id: UUID) -> Bool { f.canvas.tileView(for: id).map { !($0 is DescriptorTileNSView) } ?? false }
        // The focused zone is built before the switch returns; only the rest is paced.
        let focusedBuilt = noteIds.prefix(20).filter(isReal).count
        if focusedBuilt != 20 {
            failures.append("only \(focusedBuilt) of the focused zone's 20 tiles were real when the switch returned")
        }
        if awayMidPacing {
            // Leave while the other zones are still placeholders. Leaving saves the
            // canvas; it must still hold every tile, built or not.
            try f.runtime.switchWorkspace(to: f.workspaceWA)
            spin(0.5)
            func savedCount() throws -> Int {
                guard let root = pcRoot else { return -1 }
                return try ProjectStore(projectRoot: root).loadCanvas().tiles.filter { noteIds.contains($0.id) }.count
            }
            let afterLeaving = try savedCount()
            if afterLeaving != noteIds.count {
                failures.append("leaving mid-pacing left \(afterLeaving) of \(noteIds.count) tiles in the saved canvas")
            }
            try f.runtime.switchWorkspace(to: f.workspaceWB)
            if !pump(until: allReal, timeout: 30) { failures.append("coming back, not every tile became a real view") }
            try f.runtime.switchWorkspace(to: f.workspaceWA)
            spin(0.3)
            let afterReturn = try savedCount()
            if afterReturn != noteIds.count {
                failures.append("after coming back and leaving again \(afterReturn) of \(noteIds.count) tiles were saved")
            }
            guard failures.isEmpty else { throw Failure(description: "H9: " + failures.joined(separator: "; ")) }
            return ["  H9: leaving a workspace mid-pacing and coming back keeps all \(noteIds.count) tiles, saved and live"]
        }
        if mounted != zones.count { failures.append("only \(mounted) of \(zones.count) zones mounted") }
        if builtInSwitch > 20 {
            failures.append("the switch built \(builtInSwitch) tile views before returning; the focused zone has 20")
        }
        let allRealAfter = pump(until: allReal, timeout: 30)
        if !allRealAfter { failures.append("not every tile became a real view after the switch") }
        guard failures.isEmpty else {
            throw Failure(description: "H9: " + failures.joined(separator: "; "))
        }
        return [String(format: "  H9: a cold switch built %d of 60 views before returning (%.0f ms), the rest across later turns", builtInSwitch, switchMs)]
    }

    // MARK: - H10

    /// A click that only needs a place for one new tile must not build the
    /// whole zone — terminals and their tmux round trips included — inside it.
    private static func spawnIntoUnloadedZone() throws -> [String] {
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
        var isolated = arguments
        isolated[TmuxPersistenceConfig.enabledKey] = true
        UserDefaults.standard.setVolatileDomain(isolated, forName: UserDefaults.argumentDomain)
        guard let settings = QAIsolatedDefaults(isolatedSuiteName: "array.qa.unloaded-zone-spawn.\(UUID().uuidString)") else {
            throw Failure(description: "no isolated defaults suite")
        }
        defer { settings.removePersistentDomain(forName: settings.suiteDomainName) }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("unloaded-zone-spawn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let clientPath = scratch.appendingPathComponent("tmux-client-stand-in").path
        try "#!/bin/sh\nexec /bin/cat >/dev/null\n".write(toFile: clientPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: clientPath)
        let control = WorkspaceSwitchConfidenceChecks.SerialTmuxControl()
        setenv("ARRAY_SKIP_USER_GHOSTTY_CONFIG", "1", 1)
        let ghostty = try GhosttyRuntimeContext()

        let terminalCount = 5
        var runtimeTiles: [UUID] = []
        let f = try WorkspaceAPIChecks.makeFixture(
            settings: settings, ghostty: ghostty,
            configureRuntime: { runtime in
                runtime.spawnerTmuxPathResolver = { _ in clientPath }
                runtime.spawnerTmuxControlFactory = { _ in control }
            },
            beforeMount: { _, root in
                let store = ProjectStore(projectRoot: root.appendingPathComponent("Pb", isDirectory: true))
                var canvas = try store.loadCanvas()
                for index in 0..<terminalCount {
                    var metadata = TileMetadata(); metadata.launchProfileId = "shell"
                    var tile = Tile(id: UUID(), kind: .terminal, title: "terminal \(index)",
                                    frame: TileFrame(x: 9040 + Double(index) * 160, y: 9400, width: 150, height: 200),
                                    zPosition: .fromLegacyRank(40 + index), runtimeRef: nil, metadata: metadata)
                    tile.zoneId = dormantZone
                    runtimeTiles.append(tile.id)
                    canvas.tiles.append(tile)
                }
                try store.saveCanvas(canvas)
            }, zoneB2Size: ZoneSize(width: 1_400, height: 900))
        defer { f.tearDown() }
        f.delegate.wireCanvasCallbacks(f.canvas)
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900),
                               styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = f.canvas
        window.orderFrontOffscreenForChecks()
        window.makeKey()
        defer { window.orderOut(nil) }
        f.delegate.qaAttachWindowForOfflineCheck(window)
        spin(0.5)
        guard f.canvas.installedZonePlacement(for: f.zoneB2) == nil else {
            throw Failure(description: "H10: precondition: the target zone is already loaded")
        }
        // The user clicks the unloaded zone (arming it), then asks for a note.
        guard f.runtime.setActiveZone(f.zoneB2, reason: .click) else {
            throw Failure(description: "H10: the click did not arm the unloaded zone")
        }
        guard f.canvas.installedZonePlacement(for: f.zoneB2) == nil else {
            throw Failure(description: "H10: precondition: arming alone built the layer")
        }
        guard let palette = f.delegate.qaProfilePaletteAfterOpening(), palette.isVisible else {
            throw Failure(description: "H10: the production Command Center did not open")
        }
        palette.typeForQA(LaunchPaletteAction.newNote.displayName)
        for _ in 0..<6 where palette.selectedDisplayNameForQA != LaunchPaletteAction.newNote.displayName {
            _ = palette.keyForQA(keyCode: 125)
        }
        guard palette.selectedDisplayNameForQA == LaunchPaletteAction.newNote.displayName else {
            throw Failure(description: "H10: could not select New Note: \(palette.filteredDisplayNamesForQA)")
        }
        let tmuxBefore = WorkspaceSwitchCounters.snapshot()
        ZoneHydrationStageClock.reset()
        ZoneHydrationStageClock.isRecording = true
        let started = ProcessInfo.processInfo.systemUptime
        let returned = palette.keyForQA(keyCode: 36)
        let clickMs = (ProcessInfo.processInfo.systemUptime - started) * 1_000
        ZoneHydrationStageClock.isRecording = false
        let inClick = WorkspaceSwitchCounters.snapshot() - tmuxBefore
        let restartsInClick = ZoneHydrationStageClock.stages["terminal.restart"]?.count ?? 0
        let viewsInClick = ZoneHydrationStageClock.stages.filter { $0.key.hasPrefix("view.") }.reduce(0) { $0 + $1.value.count }
        var failures: [String] = []
        if !returned { failures.append("Return did not run the New Note action") }
        if inClick.syncTmuxOperationsOnMain > 0 {
            failures.append("\(inClick.syncTmuxOperationsOnMain) tmux round trip(s) blocked the main thread inside the click")
        }
        if restartsInClick > 0 { failures.append("\(restartsInClick) terminal(s) were restarted inside the click") }
        if viewsInClick > 0 { failures.append("\(viewsInClick) other tile view(s) were built inside the click") }
        let after = f.canvas.tilesInWorldFrames(forZoneId: f.zoneB2)?.count ?? 0
        // The zone's saved note and terminals, plus the one just spawned.
        if after != 1 + terminalCount + 1 {
            failures.append("the note did not land in the armed zone (\(after) tiles, expected \(1 + terminalCount + 1))")
        }
        // The new tile belongs on the armed zone's own ground, not displaced by
        // another zone's origin.
        if let placement = f.canvas.installedZonePlacement(for: f.zoneB2),
           let tiles = f.canvas.tilesInWorldFrames(forZoneId: f.zoneB2) {
            let rect = CGRect(x: placement.origin.x, y: placement.origin.y,
                              width: placement.size.width, height: placement.size.height)
            let outside = tiles.filter { tile in
                !rect.contains(CGRect(x: tile.frame.x, y: tile.frame.y, width: tile.frame.width, height: tile.frame.height))
            }
            if !outside.isEmpty {
                failures.append("\(outside.count) tile(s) in the armed zone lie outside its rect \(rect): "
                    + outside.map { "\($0.title) \($0.frame.x),\($0.frame.y)" }.joined(separator: "; "))
            }
        } else {
            failures.append("the armed zone has no installed placement after the click")
        }
        let allReal = pump(until: {
            runtimeTiles.allSatisfy { f.canvas.tileView(for: $0).map { !($0 is DescriptorTileNSView) } ?? false }
        }, timeout: 20)
        if !allReal { failures.append("the zone's terminals never became real after the click") }
        let totalTmux = (WorkspaceSwitchCounters.snapshot() - tmuxBefore).syncTmuxOperationsOnMain
        if totalTmux > 0 { failures.append("\(totalTmux) tmux round trip(s) blocked the main thread while the zone loaded") }
        guard failures.isEmpty else { throw Failure(description: "H10: " + failures.joined(separator: "; ")) }
        return [String(format: "  H10: a spawn into an unloaded zone returned in %.0f ms with %d views and %d terminal restarts inside the click, 0 blocking tmux calls; every terminal real afterwards", clickMs, viewsInClick, restartsInClick)]
    }
}
