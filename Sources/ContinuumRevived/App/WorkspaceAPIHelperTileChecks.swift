import AppKit
import ContinuumRevivedAgentContent
import ContinuumRevivedCore
import Foundation

/// `--workspace-api-helper-tile-check`: a lead opens and closes the tiles of its
/// own helpers through the PRODUCTION mount (`mountWorkspaceSceneAtBoot`, never
/// `install(into:)`) and the PRODUCTION dispatch entry
/// (`AppDelegate.qaWorkspaceAPI.dispatch`, the call the MCP and pi bridges make).
///
/// Fixture: the lead's project Pb sits in zoneB — pinned live, NOT armed, at a
/// non-zero origin — while another project's zone is armed and on camera, so a
/// tile placed against the armed zone instead of the lead's lands outside zoneB
/// (AGENTS.md hazard 9, `.plans/47`). The helpers are real records with a real
/// parent, no tile, and a runner that is still running.
///
/// What each act would say when it goes red is written beside it.
@MainActor
func runWorkspaceAPIHelperTileChecks() async throws {
    struct Failure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }
    func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if !(try condition()) { throw Failure(message: message) }
    }
    func rect(_ f: TileFrame) -> CGRect { CGRect(x: f.x, y: f.y, width: f.width, height: f.height) }
    guard let appSupportPath = ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] else {
        throw Failure(message: "refusing to run without CONTINUUM_APP_SUPPORT — this leg mints durable agent records and must never write a real store")
    }
    guard Bundle.main.bundleIdentifier != AppChannel.prodBundleIdentifier else {
        throw Failure(message: "refusing to run from the PROD bundle — dev channel only")
    }

    let fileManager = FileManager.default
    let now = Date(timeIntervalSince1970: 1_900_000_000)
    let tempRoot = fileManager.temporaryDirectory
        .appendingPathComponent("continuum-workspace-api-helper-tile-\(UUID().uuidString)", isDirectory: true)
    let paRoot = tempRoot.appendingPathComponent("Pa", isDirectory: true)
    let pbRoot = tempRoot.appendingPathComponent("Pb", isDirectory: true)
    let worktreeRoot = tempRoot.appendingPathComponent("Pb-worktree", isDirectory: true)
    let appSupport = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
    for dir in [paRoot, pbRoot, worktreeRoot, appSupport] { try fileManager.createDirectory(at: dir, withIntermediateDirectories: true) }
    defer { try? fileManager.removeItem(at: tempRoot) }
    // Synthetic fixture only: fake ids, fake runners, a private defaults suite.
    let suiteName = "array.qa.helper-tile.\(UUID().uuidString)"
    let settings = QAIsolatedDefaults(isolatedSuiteName: suiteName)!
    settings.removePersistentDomain(forName: suiteName)
    settings.set(false, forKey: AgentManagedModeConfig.enabledKey)
    defer { settings.removePersistentDomain(forName: suiteName) }
    AgentModelCatalog.shared.resetForQA(snapshot: AgentCatalogQAFixture.claude)

    // MARK: Fixture

    let workspaceId = UUID(uuidString: "00000000-0000-0000-0000-0000000CD201")!
    let projectPa = UUID(uuidString: "00000000-0000-0000-0000-0000000CD202")!
    let projectPb = UUID(uuidString: "00000000-0000-0000-0000-0000000CD203")!
    let zoneA = UUID(uuidString: "00000000-0000-0000-0000-0000000CD204")!
    let zoneB = UUID(uuidString: "00000000-0000-0000-0000-0000000CD205")!
    let noteA = UUID(uuidString: "00000000-0000-0000-0000-0000000CD206")!
    // A second Pb zone far from the camera: never installed, so a lead whose tile
    // sits in it has a zone that is not loaded.
    let zoneB2 = UUID(uuidString: "00000000-0000-0000-0000-0000000CD207")!
    let hiddenB = UUID(uuidString: "00000000-0000-0000-0000-0000000CD208")!

    func makeProject(id: UUID, name: String, root: URL) -> Project {
        Project(id: id, name: name, rootPath: root.path, createdAt: now, updatedAt: now,
                defaultLaunchProfileId: "shell", editorPreference: .auto,
                settings: ProjectSettings(restorePolicy: .restoreDescriptors, browserStoragePolicy: .perProject,
                                          terminalClosePolicy: .askWhenRunning))
    }
    let projectPaObj = makeProject(id: projectPa, name: "Pa", root: paRoot)
    let projectPbObj = makeProject(id: projectPb, name: "Pb", root: pbRoot)
    let storePa = ProjectStore(projectRoot: paRoot)
    let storePb = ProjectStore(projectRoot: pbRoot)
    try storePa.saveProject(projectPaObj)
    var noteTile = Tile(id: noteA, kind: .note, title: "note", frame: TileFrame(x: 640, y: 240, width: 220, height: 140),
                        zPosition: .fromLegacyRank(1), runtimeRef: nil, metadata: TileMetadata(noteId: noteA))
    noteTile.zoneId = zoneA
    try storePa.saveCanvas(CanvasState(viewport: CanvasViewport(x: 0, y: 0, zoom: 1), tiles: [noteTile], groups: [], lastActiveTileId: noteA))
    try storePb.saveProject(projectPbObj)
    var hiddenTile = Tile(id: hiddenB, kind: .note, title: "hidden", frame: TileFrame(x: 9100, y: 9100, width: 220, height: 140),
                          zPosition: .fromLegacyRank(1), runtimeRef: nil, metadata: TileMetadata(noteId: hiddenB))
    hiddenTile.zoneId = zoneB2
    try storePb.saveCanvas(CanvasState(viewport: CanvasViewport(x: 0, y: 0, zoom: 1), tiles: [hiddenTile], groups: [], lastActiveTileId: nil))

    func placement(_ zone: UUID, project: UUID, x: Double, y: Double, w: Double, h: Double, color: String, policy: ZoneHydrationPolicy) -> ZonePlacement {
        ZonePlacement(zoneId: zone, projectId: project, origin: ZonePoint(x: x, y: y),
                      size: ZoneSize(width: w, height: h), color: color, collapsed: false, hydrationPolicy: policy)
    }
    let docA = WorkspaceDocument(
        viewport: CanvasViewport(x: 0, y: 0, zoom: 1),
        zones: [placement(zoneA, project: projectPa, x: 600, y: 200, w: 900, h: 700, color: "blue", policy: .automatic),
                placement(zoneB, project: projectPb, x: 3000, y: 400, w: 2400, h: 1800, color: "red", policy: .pinnedLive),
                placement(zoneB2, project: projectPb, x: 9000, y: 9000, w: 900, h: 700, color: "green", policy: .automatic)],
        zoneZOrder: [zoneA, zoneB, zoneB2], lastActiveZoneId: zoneA)
    try WorkspaceStore(workspaceId: workspaceId, applicationSupportDirectory: appSupport).save(docA)
    var appRegistry = Registry.empty()
    appRegistry.lastActiveWorkspaceId = workspaceId
    appRegistry.workspaces = [WorkspaceEntry(id: workspaceId, name: "A", projectIds: [projectPa, projectPb], createdAt: now, updatedAt: now)]
    appRegistry.projects = [
        ProjectEntry(id: projectPa, name: "Pa", rootPath: paRoot.path, workspaceId: workspaceId, lastOpenedAt: now, pinned: false, missing: false),
        ProjectEntry(id: projectPb, name: "Pb", rootPath: pbRoot.path, workspaceId: workspaceId, lastOpenedAt: now, pinned: false, missing: false),
    ]
    let registryStore = RegistryStore(applicationSupportDirectory: appSupport)
    try registryStore.save(appRegistry)

    let browserEngine = BrowserEngineContext()
    defer { browserEngine.shutdown() }
    let zoneRegistry = ZoneRuntimeRegistry(closeOnZero: true, makeController: { projectId in
        if projectId == projectPa { return ZoneRuntimeController(projectRoot: paRoot, projectStore: storePa, project: projectPaObj) }
        if projectId == projectPb { return ZoneRuntimeController(projectRoot: pbRoot, projectStore: storePb, project: projectPbObj) }
        throw Failure(message: "unexpected projectId in factory: \(projectId)")
    })
    let bootCanvasState = try storePa.loadCanvas()
    let canvas = CanvasNSView(
        canvasState: bootCanvasState, activeZone: docA.zones.first(where: { $0.projectId == projectPa }),
        zoneRenderModels: docA.zones.map { CanvasNSView.ZoneRenderModel(placement: $0, displayName: "Zone") })
    canvas.frame = CGRect(x: 0, y: 0, width: 2000, height: 1200)
    // A real window (offscreen), so the drag in the gesture probe is a real pointer
    // drag through NSApp.sendEvent and Focus Mode has a content view to cover.
    let hostView = NSView(frame: canvas.frame)
    hostView.addSubview(canvas)
    let window = HelperTileKeyWindow(contentRect: canvas.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = hostView
    window.orderFrontOffscreenForChecks()
    window.makeKey()
    defer { window.orderOut(nil) }

    let delegate = AppDelegate()
    delegate.qaSettingsDefaults = settings
    // Every runner holds its turn open until it is stopped: "the agent is
    // running" is then a fact of the supervisor, not of this fixture's timing.
    var runners: [AgentID: ScriptedAgentRunner] = [:]
    // While set, the helpers `agent.delegate` makes (and every lead's wake turn)
    // finish their turn instead of holding it: the Tidy probe needs finished helpers.
    var finishingHelpers = false
    let agentStoreDirectory = URL(fileURLWithPath: appSupportPath, isDirectory: true).appendingPathComponent("workspace-api-helper-tile-check", isDirectory: true)
    let supervisor = AgentSupervisor(
        store: AgentStore(applicationSupportDirectory: agentStoreDirectory),
        makeRunner: { launch -> AgentRunning in
            if finishingHelpers {
                let turn = UUID().uuidString
                let finishing = ScriptedAgentRunner(script: [
                    .turnStarted(threadId: "fixture", turnId: turn),
                    .turnCompleted(threadId: "fixture", turnId: turn, outcome: .completed, errorMessage: nil),
                ])
                runners[launch.record.id] = finishing
                return finishing
            }
            let runner = ScriptedAgentRunner(
                script: [.turnStarted(threadId: "fixture", turnId: "held-\(launch.record.id.rawValue.uuidString)")],
                holdUntilStopped: true)
            runners[launch.record.id] = runner
            return runner
        },
        submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: appSupport),
        transcriptStore: AgentTranscriptStore(root: appSupport.appendingPathComponent("transcripts")))
    delegate.agentSupervisor = supervisor
    supervisor.workspaceToolsPermission = { .askFirst }
    let runtime = WorkspaceRuntime(
        boot: try zoneRegistry.acquire(projectId: projectPa), workspaceId: workspaceId, document: docA,
        registry: zoneRegistry, focusBroker: delegate.qaFocusBroker, registryStore: registryStore,
        ghostty: nil, browserEngine: browserEngine)
    delegate.qaPrepareForBootMountCheck(canvas: canvas, browserEngine: browserEngine, runtime: runtime, registryStore: registryStore)
    let bootSpawner = TileSpawner(canvasView: canvas, ghostty: nil, browserEngine: browserEngine, projectStore: storePa, project: projectPaObj)
    // === The production seam. NOT `install(into:)`. ===
    try delegate.mountWorkspaceSceneAtBoot(
        canvasView: canvas, spawner: bootSpawner, projectStore: storePa,
        canvasState: bootCanvasState, installsGlobalEventMonitors: false)
    canvas.layoutSubtreeIfNeeded()
    // Managed mode from the private suite (off), never this machine's defaults.
    supervisor.configureManagedMode(defaults: settings)
    supervisor.workspaceToolsPermission = { .askFirst }
    defer { supervisor.stopAll() }

    let api = delegate.qaWorkspaceAPI
    var prompts: [WorkspaceAPIService.ScopeApprovalPrompt] = []
    var decisions: [WorkspaceAPIService.ScopeApprovalDecision] = []
    api.approvalHandler = { prompt in
        prompts.append(prompt)
        return decisions.isEmpty ? .deny : decisions.removeFirst()
    }

    let model = AgentModelCatalog.shared.snapshot(for: .claudeCode).seedModel!
    let spawner = try runtime.ensureSpawner(forProjectId: projectPb)
    let zoneBScope = CreationScope(projectId: projectPb, projectRoot: pbRoot.path, homeRelativePath: nil, source: .zone, zoneId: zoneB)
    guard let zoneBPlacement = canvas.installedZonePlacement(for: zoneB) else { throw Failure(message: "setup: zoneB has no installed layer") }
    let zoneBRect = CGRect(x: zoneBPlacement.origin.x, y: zoneBPlacement.origin.y,
                           width: zoneBPlacement.size.width, height: zoneBPlacement.size.height)
    func agentTile(for id: AgentID, in agentSpawner: TileSpawner, scope: CreationScope) throws -> UUID {
        guard case let .spawned(tile) = agentSpawner.spawnManagedAgentForExistingAgent(id, supervisor: supervisor, creationScope: scope) else {
            throw Failure(message: "setup: no tile for \(id)")
        }
        supervisor.attach(agentID: id, to: tile)
        delegate.wireManagedAgentTile(tile, agentID: id)
        return tile
    }
    // The LEAD: a user-started agent with its own tile in zoneB.
    let lead = supervisor.spawn(role: nil, prompt: nil, cwd: pbRoot, harness: .claudeCode, model: model, thinking: "low",
                                projectId: projectPb, projectRoot: pbRoot, displayName: "Lead")
    try expect(supervisor.setWorkspaceToolsEnabled(agentID: lead, true) || supervisor.records[lead]?.workspaceToolsEnabled == true,
               "setup: the lead may use workspace tools")
    let leadTile = try agentTile(for: lead, in: spawner, scope: zoneBScope)

    /// A helper: a real child record, no tile, and a runner that is running.
    func helper(_ name: String, of parent: AgentID, checkout: URL? = nil, running: Bool = true) async throws -> AgentID {
        let id = try supervisor.spawn(
            role: nil, prompt: nil, cwd: checkout ?? pbRoot, harness: .claudeCode, model: model, thinking: "low",
            projectId: projectPb, projectRoot: pbRoot, parentAgentID: parent, isolated: false,
            displayName: name, checkoutOverride: checkout)
        if running {
            try expect(supervisor.send("work", to: id), "setup: \(name) accepted its first prompt")
            let started = await waitUntil(timeout: 10, pollInterval: 0.02) { supervisor.isRunning(id) && runners[id] != nil }
            try expect(started, "setup: \(name) is running")
        }
        return id
    }
    let h1 = try await helper("Helper one", of: lead)
    let grandchildParent = try await helper("Helper two (own checkout)", of: lead, checkout: worktreeRoot)
    let grandchild = try await helper("Grandchild", of: grandchildParent)
    let stranger = try await helper("Stranger", of: lead, running: false)
    // The stranger is made unrelated: a user-started agent with no parent at all.
    let outsider = supervisor.spawn(role: nil, prompt: nil, cwd: pbRoot, harness: .claudeCode, model: model, thinking: "low",
                                    projectId: projectPb, projectRoot: pbRoot, displayName: "Outsider")
    let outsidersHelper = try await helper("Outsider's helper", of: outsider, running: false)
    // `stranger` is a child of the lead: it exists to prove an id of the lead's
    // own family is accepted; the refusals use `outsider` and `outsidersHelper`.
    _ = stranger

    var requestCounter = 0
    func nextRequestId() -> String { requestCounter += 1; return "helper-tile-req-\(requestCounter)" }
    func dispatch(_ op: String, _ agent: AgentID?, as caller: AgentID? = nil, _ extra: [String: Any] = [:],
                  isCancelled: @escaping () -> Bool = { false }) -> WorkspaceAPIService.Reply {
        var payload = extra
        if let agent { payload["agentId"] = agent.rawValue.uuidString }
        return api.dispatch(agentId: caller ?? lead, requestId: nextRequestId(), op: op, payload: payload, isCancelled: isCancelled)
    }
    func result(_ reply: WorkspaceAPIService.Reply, _ what: String) throws -> [String: AnyHashableJSON] {
        guard case let .result(object) = reply else { throw Failure(message: "\(what): expected a result, got \(reply)") }
        return object
    }
    func failure(_ reply: WorkspaceAPIService.Reply, _ code: WorkspaceAPIError.Code, _ what: String) throws -> WorkspaceAPIError {
        guard case let .error(error) = reply else { throw Failure(message: "\(what): expected \(code.rawValue), got \(reply)") }
        try expect(error.code == code, "\(what): expected \(code.rawValue), got \(error.code.rawValue) (\(error.message))")
        return error
    }
    func uuid(_ value: AnyHashableJSON?) -> UUID? { value?.string.flatMap(UUID.init(uuidString:)) }
    func worldRect(_ tileId: UUID) -> CGRect? { canvas.navigationTileSnapshot(for: tileId).map { rect($0.worldFrame) } }
    func agentTileIds() -> Set<UUID> { Set(canvas.allWorkspaceTiles().filter { $0.kind == .managedAgent }.map(\.id)) }
    func persistedTiles() throws -> [Tile] { try storePb.loadCanvas().tiles }
    func worldFrames(except excluded: Set<UUID>) -> [UUID: TileFrame] {
        Dictionary(uniqueKeysWithValues: canvas.allWorkspaceTiles().filter { !excluded.contains($0.id) }.compactMap { tile in
            canvas.navigationTileSnapshot(for: tile.id).map { (tile.id, $0.worldFrame) }
        })
    }
    struct Baselines {
        let armed: UUID?, focus: FocusSurfaceID?, selection: UUID?, viewportApplies: Int, generation: UInt64
    }
    func baselines() -> Baselines {
        Baselines(armed: canvas.armedZoneId, focus: delegate.qaFocusBroker.activeSurface,
                  selection: canvas.canvasState.lastActiveTileId, viewportApplies: canvas.qaViewportApplyCount,
                  generation: runtime.interactionGeneration)
    }
    func expectPreserved(_ before: Baselines, _ what: String) throws {
        try expect(canvas.armedZoneId == before.armed, "\(what): the armed zone must not change")
        try expect(delegate.qaFocusBroker.activeSurface == before.focus, "\(what): keyboard focus must not change")
        try expect(canvas.canvasState.lastActiveTileId == before.selection, "\(what): the selection must not change")
        try expect(canvas.qaViewportApplyCount == before.viewportApplies, "\(what): the camera must not move")
        try expect(runtime.interactionGeneration == before.generation, "\(what): a programmatic operation is not a user interaction")
    }
    struct AgentFacts: Equatable {
        let providerSessionId: String?, codexThreadId: String?, harness: AgentHarness?, model: String
        let parent: AgentID?, archivedAt: Date?, closeRequestedAt: Date?, settled: Bool
    }
    func facts(_ id: AgentID) -> AgentFacts? {
        supervisor.records[id].map {
            AgentFacts(providerSessionId: $0.providerSessionId, codexThreadId: $0.codexThreadId, harness: $0.harness, model: $0.model,
                       parent: $0.parentAgentID, archivedAt: $0.archivedAt, closeRequestedAt: $0.closeRequestedAt,
                       settled: $0.settledOverride == .settled)
        }
    }

    try expect(canvas.armedZoneId == zoneA && canvas.zoneId(containing: leadTile) == zoneB,
               "fixture: zoneA is armed while the lead's tile sits in zoneB (\(String(describing: canvas.armedZoneId)))")
    for id in [h1, grandchildParent, grandchild, stranger, outsidersHelper] {
        try expect(supervisor.records[id]?.tileId == nil, "fixture: \(id) starts with no tile")
    }

    // 1 · The gap this closes: reveal cannot help a tileless helper.
    let revealRefused = try failure(dispatch("agent.reveal", h1), .notFound, "agent.reveal on a tileless helper")
    try expect(revealRefused.message.contains("no tile"), "reveal: the existing refusal says the helper has no tile, got \(revealRefused.message)")
    print("PASS the gap: agent.reveal on a tileless helper is not_found")

    // 2 · Grants — Ask first: the first open asks, a denial opens nothing.
    let beforeDenied = baselines()
    let tilesBeforeDenied = agentTileIds()
    let denied = try failure(dispatch("agent.open_tile", h1), .scopeApprovalRequired, "open under Ask first, user declines")
    try expect(prompts.count == 1 && prompts[0].op == .agentOpenTile && prompts[0].agentId == lead && denied.approvalRequestId == prompts[0].requestId,
               "grants: the trusted prompt ran for agent.open_tile, got \(prompts)")
    try expect(agentTileIds() == tilesBeforeDenied && supervisor.records[h1]?.tileId == nil, "grants: a declined open creates nothing")
    try expectPreserved(beforeDenied, "declined open")
    print("PASS Ask first: a declined open prompts once and creates nothing")

    // 3 · Open: the tile lands in the LEAD's zone, in WORLD space.
    decisions = [.allowForSession]
    let factsBefore = facts(h1)
    let structureBefore = runtime.structuralRevision
    let framesBefore = worldFrames(except: [])
    let before = baselines()
    let opened = try result(dispatch("agent.open_tile", h1), "open a tileless helper")
    try expect(prompts.count == 2, "grants: allow-for-session answered the second prompt")
    guard let h1Tile = uuid(opened["tileId"]) else { throw Failure(message: "open: the result carries no tileId: \(opened)") }
    try expect(opened["created"]?.bool == true && uuid(opened["agentId"]) == h1.rawValue, "open: created=true for the helper: \(opened)")
    try expect(canvas.zoneId(containing: h1Tile) == zoneB && uuid(opened["actualZoneId"]) == zoneB,
               "open: the tile is installed in the LEAD's zone, not the armed one — zone \(String(describing: canvas.zoneId(containing: h1Tile)))")
    guard let h1Rect = worldRect(h1Tile) else { throw Failure(message: "open: the new tile has no world frame") }
    try expect(zoneBRect.contains(h1Rect), "open: the tile's WORLD frame \(h1Rect) lies inside the lead's zone rect \(zoneBRect)")
    try expect(!h1Rect.intersects(worldRect(leadTile)!.insetBy(dx: 0.5, dy: 0.5)), "open: the tile dodges the lead's own tile")
    let reported = opened["actualWorldRect"]?.object
    try expect((reported?["x"]?.value as? NSNumber)?.doubleValue == h1Rect.origin.x && (reported?["y"]?.value as? NSNumber)?.doubleValue == h1Rect.origin.y,
               "open: the reported rect is the live WORLD rect, got \(String(describing: reported))")
    try expect(supervisor.records[h1]?.tileId == h1Tile && canvas.tileRecord(for: h1Tile)?.kind == .managedAgent,
               "open: the record is bound to a managed-agent tile")
    let onDisk = try persistedTiles().first(where: { $0.id == h1Tile })
    try expect(onDisk != nil && rect(onDisk!.frame) == h1Rect && onDisk?.zoneId == zoneB,
               "open: canvas.json holds the same WORLD frame in zoneB, got \(String(describing: onDisk))")
    try expectPreserved(before, "open")
    try expect(opened["presentationEffects"]?.object?["camera"]?.string == "preserved", "open: presentation reports preserved")
    try expect(runtime.structuralRevision > structureBefore, "open: the structural revision moved")
    try expect(worldFrames(except: [h1Tile]) == framesBefore, "open: no other tile moved")
    try expect(supervisor.isRunning(h1) && opened["agentRunning"]?.bool == true && runners[h1]?.stopCount == 0 && runners[h1]?.runCount == 1,
               "open: the helper is still running its one turn — nothing was started or stopped")
    try expect(facts(h1) == factsBefore, "open: the agent's session, harness, model and parent are untouched")
    print("PASS open on a tileless helper: tile in the lead's zone, WORLD frame \(h1Rect) inside \(zoneBRect), persisted, presentation preserved")

    // 4 · Idempotent: a second open returns the same tile and creates nothing.
    let countBeforeAgain = agentTileIds().count
    let structureAgain = runtime.structuralRevision
    let again = try result(dispatch("agent.open_tile", h1), "open the same helper again")
    try expect(uuid(again["tileId"]) == h1Tile && again["created"]?.bool == false, "open twice: the same tile comes back with created=false: \(again)")
    try expect(agentTileIds().count == countBeforeAgain && runtime.structuralRevision == structureAgain && prompts.count == 2,
               "open twice: nothing was created, nothing was written, nobody was asked again")
    print("PASS open twice returns the same tile")

    // 5 · A second helper, with its own checkout and a lead already holding
    //     tiles: placement dodges every sibling, and `presentation` is honoured.
    let h2 = grandchildParent
    let cameraBefore = canvas.qaViewportApplyCount
    let h2Open = try result(dispatch("agent.open_tile", h2, ["presentation": ["camera": "revealResult"]]), "open a helper in its own checkout, asking for a camera reveal")
    guard let h2Tile = uuid(h2Open["tileId"]), let h2Rect = worldRect(h2Tile) else { throw Failure(message: "open 2: no tile: \(h2Open)") }
    try expect(canvas.zoneId(containing: h2Tile) == zoneB && zoneBRect.contains(h2Rect), "open 2: lands in zoneB, inside its rect (\(h2Rect))")
    try expect(!h2Rect.intersects(h1Rect.insetBy(dx: 0.5, dy: 0.5)) && !h2Rect.intersects(worldRect(leadTile)!.insetBy(dx: 0.5, dy: 0.5)),
               "open 2: the second helper's tile dodges its sibling and the lead")
    // Targeting is not arming: the lead's zone is not the armed one, so a camera
    // reveal into it is unavailable (as `agent.reveal` is) and the camera stays.
    try expect(h2Open["presentationEffects"]?.object?["camera"]?.string == "unavailable" && canvas.qaViewportApplyCount == cameraBefore,
               "open 2: presentation asked for the camera into an unarmed zone; it is reported unavailable and the camera stays: \(h2Open["presentationEffects"] as Any)")
    // A user who just acted wins: the tile is still opened, the camera is not moved.
    // (a real keystroke through the app's event path, as the open check does)
    let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, characters: "x",
                               charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7)!
    NSApp.sendEvent(key)
    let h3Open = try result(dispatch("agent.open_tile", grandchild, ["presentation": ["camera": "revealResult"]]), "open with a recently active user")
    let cameraAfter = canvas.qaViewportApplyCount
    try expect(uuid(h3Open["tileId"]) != nil && h3Open["created"]?.bool == true && h3Open["presentationEffects"]?.object?["camera"]?.string == "deferred",
               "open 3: the tile opens and the camera reveal is deferred while the user is active: \(h3Open["presentationEffects"] as Any)")
    try expect(canvas.qaViewportApplyCount == cameraAfter, "open 3: a deferred reveal moved nothing")
    guard let h3Tile = uuid(h3Open["tileId"]) else { throw Failure(message: "open 3: no tile") }
    // The user stops typing: later steps run with an idle user.
    let idleUptime = ProcessInfo.processInfo.systemUptime + 600
    runtime.engagementClock = { idleUptime }
    print("PASS a second and third open dodge siblings; presentation asks are reported truthfully, and deferred for an active user")

    // 6 · Non-descendants are refused — open and close — and nothing is created.
    let tilesBeforeRefusals = agentTileIds()
    let refused = [
        try failure(dispatch("agent.open_tile", outsider), .permissionDenied, "open an unrelated agent"),
        try failure(dispatch("agent.open_tile", outsidersHelper), .permissionDenied, "open another lead's helper"),
        try failure(dispatch("agent.open_tile", lead), .permissionDenied, "open the caller itself"),
        try failure(dispatch("agent.open_tile", AgentID(rawValue: UUID())), .permissionDenied, "open an unknown agent"),
        try failure(dispatch("agent.close_tile", outsidersHelper), .permissionDenied, "close another lead's helper"),
        try failure(dispatch("agent.close_tile", lead), .permissionDenied, "close the caller's own tile"),
        try failure(dispatch("agent.close_tile", AgentID(rawValue: UUID())), .permissionDenied, "close an unknown agent"),
        try failure(dispatch("agent.open_tile", h1, as: outsider), .permissionDenied, "open as an agent that created nothing"),
    ]
    try expect(Set(refused.map(\.message)).count <= 3 && refused.allSatisfy { !$0.message.contains(outsidersHelper.rawValue.uuidString) },
               "refusals: the messages disclose no identity")
    try expect(agentTileIds() == tilesBeforeRefusals && supervisor.records[outsidersHelper]?.tileId == nil && supervisor.records[outsider]?.tileId == nil,
               "refusals: no tile was created for anyone outside the lead's family")
    // An outsider that HAS a tile keeps it: close names it and nothing happens.
    let strangerTile = try agentTile(for: outsidersHelper, in: spawner, scope: zoneBScope)
    _ = try failure(dispatch("agent.close_tile", outsidersHelper), .permissionDenied, "close a non-descendant that has a tile")
    try expect(canvas.tileRecord(for: strangerTile) != nil && supervisor.records[outsidersHelper]?.tileId == strangerTile,
               "refusals: a non-descendant's tile is left exactly where it was")
    print("PASS open and close refuse a non-descendant, the caller itself and unknown ids, disclosing nothing")

    // 7 · Close is a gated op of its own under Ask first: a decline closes nothing.
    let promptsBeforeClose = prompts.count
    let declinedClose = try failure(dispatch("agent.close_tile", h1), .scopeApprovalRequired, "close under Ask first, user declines")
    try expect(prompts.count == promptsBeforeClose + 1 && prompts.last?.op == .agentCloseTile && declinedClose.approvalRequestId == prompts.last?.requestId,
               "grants: the trusted prompt ran for agent.close_tile")
    try expect(canvas.tileRecord(for: h1Tile) != nil && supervisor.records[h1]?.tileId == h1Tile, "grants: a declined close leaves the tile")
    decisions = [.allowForSession]

    // 8 · The user is using a tile: close is refused with target_conflict.
    let conflictsBefore = (agentTileIds(), try persistedTiles().count)
    func persistedCount() throws -> Int { try persistedTiles().count }
    func expectKept(_ reason: String, _ what: String) throws {
        let error = try failure(dispatch("agent.close_tile", h1), .targetConflict, what)
        try expect(error.message.hasPrefix(reason), "\(what): the reason is \(reason), got \(error.message)")
        try expect(canvas.tileRecord(for: h1Tile) != nil && supervisor.records[h1]?.tileId == h1Tile
                   && agentTileIds() == conflictsBefore.0 && persistedCount() == conflictsBefore.1,
                   "\(what): the tile is still on the canvas, bound and saved")
        try expect(supervisor.isRunning(h1), "\(what): the helper is untouched")
    }
    try expect(delegate.qaFocusBroker.enterScope(.tile(h1Tile), reason: .tileSpawned), "user: focus the helper's tile")
    try expectKept("focused", "close a focused tile")
    try expect(delegate.qaFocusBroker.enterScope(.tile(leadTile), reason: .tileSpawned), "user: focus moves back to the lead")
    canvas.tileSelection.selectOnly(h1Tile)
    try expectKept("selected", "close a selected tile")
    canvas.tileSelection.clear()
    canvas.onTileHoverChanged?(h1Tile, true)
    try expectKept("hovered", "close a hovered tile")
    canvas.onTileHoverChanged?(h1Tile, false)
    try expect(canvas.beginGeometryEdit(.moveTile, tileIds: [h1Tile], includeAllZones: true), "user: begin a real drag")
    try expectKept("gesture_active", "close a tile being dragged")
    canvas.cancelGeometryEdit()
    guard let h1View = canvas.tileView(for: h1Tile) as? ManagedAgentTileNSView, let composer = h1View.qaComposerForChecks else {
        throw Failure(message: "user: the helper's tile has no composer")
    }
    await composer.qaAwaitDraftRestore()
    composer.textView.insertText("half a thought", replacementRange: NSRange(location: 0, length: 0))
    try expect(h1View.hasUnsentDraft, "user: the composer holds unsent words")
    try expectKept("typed_into", "close a tile with an unsent draft")
    composer.textView.insertText("", replacementRange: NSRange(location: 0, length: (composer.textView.string as NSString).length))
    try expect(!h1View.hasUnsentDraft, "user: the draft is gone again")
    try expectKept("recently_used", "close a tile the user typed in a moment ago")
    print("PASS a tile the user is using is refused with target_conflict: focused, selected, hovered, gesture_active, typed_into, recently_used")

    // 9 · Close: only the tile goes. The agent, its session and transcript stay.
    delegate.helperTileTidyNow = { Date().addingTimeInterval(HelperTileUserActivity.recentWindow + 60) }
    let factsBeforeClose = facts(h1)
    let transcriptBeforeClose = supervisor.transcriptDocumentProjection(for: h1)
    let framesBeforeClose = worldFrames(except: [h1Tile])
    let beforeClose = baselines()
    let sessionStore = runtime.controller(for: projectPb)?.managedSessionStore
    let closed = try result(dispatch("agent.close_tile", h1), "close the idle helper's tile")
    try expect(closed["closed"]?.bool == true && uuid(closed["tileId"]) == h1Tile && closed["agentRunning"]?.bool == true,
               "close: closed=true for the helper's tile, agent still running: \(closed)")
    try expect(canvas.tileRecord(for: h1Tile) == nil && canvas.tileView(for: h1Tile) == nil && !agentTileIds().contains(h1Tile),
               "close: the tile left the canvas")
    try expect(!(try persistedTiles().contains { $0.id == h1Tile }), "close: canvas.json no longer holds the tile")
    try expect(((try? sessionStore?.load(tileId: h1Tile)) ?? nil) == nil, "close: the tile's own session record went with it")
    try expect(supervisor.records[h1] != nil && supervisor.records[h1]?.tileId == nil, "close: the agent record stays, unbound")
    try expect(supervisor.records[h1]?.archivedAt == nil && supervisor.records[h1]?.closeRequestedAt == nil && facts(h1) == factsBeforeClose,
               "close: not archived, not closed, session and identity unchanged (\(String(describing: facts(h1))))")
    try expect(supervisor.isRunning(h1) && runners[h1]?.stopCount == 0 && runners[h1]?.completedRuns == 0,
               "close: the helper's runner was not stopped — stopCount \(String(describing: runners[h1]?.stopCount))")
    let delta = AgentRuntimeEvent.contentDelta(threadId: "fixture", turnId: "held-\(h1.rawValue.uuidString)", streamKind: .assistant, delta: "still working after the tile closed")
    try expect(runners[h1]?.emit(delta) == true, "close: the live turn still accepts events")
    let transcriptGrew = await waitUntil(timeout: 10, pollInterval: 0.02) {
        supervisor.transcriptDocumentProjection(for: h1) != transcriptBeforeClose
    }
    try expect(transcriptGrew, "close: the agent keeps writing its transcript with no tile")
    try expect(worldFrames(except: [h1Tile]) == framesBeforeClose, "close: no other tile moved (no layout settle)")
    try expectPreserved(beforeClose, "close")
    try expect(supervisor.helperLead(for: h1) == lead && supervisor.children(of: lead).contains(h1),
               "close: the helper's row still belongs under its lead")
    let closedAgain = try result(dispatch("agent.close_tile", h1), "close the same helper again")
    try expect(closedAgain["closed"]?.bool == false && closedAgain["tileId"] == nil, "close twice: nothing left to close, closed=false")
    print("PASS close removes the tile only: record, session, transcript and running agent remain; second close is a no-op")

    // 10 · Open again after a close: the night's cycle works, and lands in the zone again.
    let reopened = try result(dispatch("agent.open_tile", h1), "reopen the closed helper")
    guard let reopenedTile = uuid(reopened["tileId"]), let reopenedRect = worldRect(reopenedTile) else { throw Failure(message: "reopen: no tile") }
    try expect(reopened["created"]?.bool == true && canvas.zoneId(containing: reopenedTile) == zoneB && zoneBRect.contains(reopenedRect)
               && supervisor.isRunning(h1), "reopen: a fresh tile in the lead's zone for the still-running helper")
    let h3Rect = worldRect(h3Tile)!
    try expect(!reopenedRect.intersects(h2Rect.insetBy(dx: 0.5, dy: 0.5)) && !reopenedRect.intersects(h3Rect.insetBy(dx: 0.5, dy: 0.5)),
               "reopen: dodges the siblings that are still open")
    _ = try result(dispatch("agent.close_tile", h1), "close again after reopening")
    _ = try result(dispatch("agent.close_tile", h2), "close the second helper")
    _ = try result(dispatch("agent.close_tile", grandchild), "close the grandchild (a descendant, not a child)")
    try expect(agentTileIds() == [leadTile, strangerTile], "cycle: only the lead's and the outsider's tiles remain")
    print("PASS open → close → open cycles; a grandchild is a descendant")

    // 11 · Free: the same operations need no prompt at all.
    supervisor.workspaceToolsPermission = { .free }
    prompts.removeAll()
    decisions = []
    let freeOpen = try result(dispatch("agent.open_tile", h2), "open under Free")
    _ = try result(dispatch("agent.close_tile", h2), "close under Free")
    try expect(prompts.isEmpty && freeOpen["created"]?.bool == true, "Free: neither operation prompts inside the project")
    _ = try failure(dispatch("agent.open_tile", outsidersHelper), .permissionDenied, "Free still refuses a non-descendant")
    print("PASS Free within a project: no prompts, and still descendants only")

    // 12 · After a reload the closed state persists.
    let persistedClosed = try result(dispatch("agent.open_tile", h1), "open for the reload leg")
    guard uuid(persistedClosed["tileId"]) != nil else { throw Failure(message: "reload: no tile") }
    let closedForReload = try result(dispatch("agent.close_tile", h1), "close for the reload leg")
    guard let closedTile = uuid(closedForReload["tileId"]) else { throw Failure(message: "reload: no closed tile") }
    // Flush what the app would flush on quit, then read it all back cold.
    try runtime.controller(for: projectPb)?.flushCanvasSave()
    let coldStore = AgentStore(applicationSupportDirectory: agentStoreDirectory)
    let coldRecord = try coldStore.load(id: h1)
    try expect(coldRecord != nil && coldRecord?.tileId == nil && coldRecord?.parentAgentID == lead && coldRecord?.archivedAt == nil,
               "reload: the agent's record on disk is unbound, un-archived and still the lead's helper, got \(String(describing: coldRecord?.tileId))")
    let coldCanvas = try ProjectStore(projectRoot: pbRoot).loadCanvas()
    try expect(!coldCanvas.tiles.contains { $0.id == closedTile }, "reload: canvas.json on disk does not hold the closed tile")
    try expect(((try? ManagedAgentSessionStore(projectRoot: pbRoot).load(tileId: closedTile)) ?? nil) == nil,
               "reload: no managed-session record survives for the closed tile")
    let coldSupervisor = AgentSupervisor(
        store: AgentStore(applicationSupportDirectory: agentStoreDirectory),
        makeRunner: { _ in ScriptedAgentRunner(script: []) },
        submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: appSupport),
        transcriptStore: AgentTranscriptStore(root: appSupport.appendingPathComponent("transcripts")))
    coldSupervisor.configureManagedMode(defaults: settings)
    _ = coldSupervisor.restore()
    try expect(coldSupervisor.records[h1] != nil && coldSupervisor.records[h1]?.tileId == nil && coldSupervisor.records[h1]?.parentAgentID == lead,
               "reload: a supervisor that restores from disk finds the helper tile-less and still the lead's")
    try expect(coldSupervisor.records[lead]?.tileId == leadTile, "reload: and the lead keeps its own tile")
    coldSupervisor.stopAll()
    print("PASS after a reload the closed state persists: record unbound, canvas.json and session store without the tile")

    // MARK: Review blockers
    //
    // Each probe is independent and reports on its own, so a run shows every
    // blocker's state rather than stopping at the first. The state they share is
    // put back between them (`resetProbeState`).
    var probeFailures: [String] = []
    let agentStore = { AgentStore(applicationSupportDirectory: agentStoreDirectory) }
    // The records live in the store's `agents` folder; read-only, no save lands.
    func setAgentStoreWritable(_ writable: Bool) {
        try? FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555],
                                               ofItemAtPath: agentStoreDirectory.appendingPathComponent("agents").path)
    }
    @MainActor func expectSavesFail() throws {
        guard var changed = try agentStore().load(id: h1) else { throw Failure(message: "control: the store holds no record for the helper") }
        changed.displayName += " (control)"
        var failed = false
        do { try agentStore().upsert(changed) } catch { failed = true }
        try expect(failed, "control: with the store read-only a save really fails")
    }
    func resetProbeState() {
        setAgentStoreWritable(true)
        api._beforeCommitHook = nil
        api._beforePresentationHook = nil
        delegate.qaCloseFocusMode()
        if canvas.isGeometryGestureActive { canvas.cancelGeometryEdit() }
        supervisor.workspaceToolsPermission = { .free }
        decisions = []
        api.approvalHandler = { prompt in
            prompts.append(prompt)
            return decisions.isEmpty ? .deny : decisions.removeFirst()
        }
        delegate.helperTileTidyNow = { Date().addingTimeInterval(HelperTileUserActivity.recentWindow + 60) }
        finishingHelpers = false
        // Put the tiles away without the code under test: a probe's failure must
        // not become the next one's.
        for toClose in [h1, h2, grandchild, stranger] { try? supervisor.foldBack(toClose) }
    }
    func probe(_ name: String, _ body: () async throws -> Void) async {
        resetProbeState()
        do {
            try await body()
            print("PASS \(name)")
        } catch {
            probeFailures.append("\(name): \(error)")
            print("FAIL: \(name): \(error)")
        }
        resetProbeState()
    }
    func settle(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    // B1 · A pointer drag is live while the lead opens a helper (auto layout on).
    //      Adding a tile settles the zone, and the settle commits the geometry
    //      transaction that is open: the person's drag. Refused instead.
    await probe("open while the user drags a tile is refused (gesture_active); the drag completes, a later open works") {
        try expect(canvas.isAutoLayoutEnabled, "control: auto layout is on — the settle that touches the open transaction only runs then")
        let host: NSView = canvas.superview ?? canvas
        guard let noteView = canvas.tileView(for: noteA) else { throw Failure(message: "the note has no view") }
        var grab: NSPoint?
        scan: for y in [0.5, 0.35, 0.65, 0.8, 0.2].map({ noteView.chromeBarHeight * $0 }) {
            for step in [0.1, 0.14, 0.9, 0.86, 0.5, 0.3, 0.7, 0.06, 0.94] {
                let local = NSPoint(x: noteView.bounds.width * step, y: y)
                guard noteView.qaDragKindIsMove(at: local) else { continue }
                let candidate = noteView.convert(local, to: nil)
                let hit = canvas.hitTest(canvas.convert(canvas.convert(candidate, from: nil), to: host))
                if hit === noteView || (hit?.isDescendant(of: noteView) == true && !(hit is NSControl)) { grab = candidate; break scan }
            }
        }
        guard let start = grab else { throw Failure(message: "control: the note has no empty title-bar point to grab") }
        var clock = ProcessInfo.processInfo.systemUptime
        @MainActor func send(_ type: NSEvent.EventType, _ point: NSPoint) throws {
            clock += 0.016
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: clock,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                 pressure: type == .leftMouseUp ? 0 : 1)
            else { throw Failure(message: "could not synthesize \(type)") }
            NSApp.sendEvent(event)
            canvas.layoutSubtreeIfNeeded()
        }
        let noteBefore = worldRect(noteA)
        let tilesBefore = agentTileIds()
        // The person's app is active when they click; an inactive check app would
        // eat the press as an activation click (as in `AutoLayoutFanoutChecks`).
        guard let firstMouse = class_getInstanceMethod(NSView.self, #selector(NSView.acceptsFirstMouse(for:))) else {
            throw Failure(message: "could not prepare the pointer events")
        }
        let always: @convention(block) (NSView, NSEvent?) -> Bool = { _, _ in true }
        let usual = method_setImplementation(firstMouse, imp_implementationWithBlock(always))
        defer { method_setImplementation(firstMouse, usual) }
        try send(.leftMouseDown, start)
        var last = start
        for i in 1...8 {
            last = NSPoint(x: start.x + Double(i) * 6, y: start.y - Double(i) * 3)
            try send(.leftMouseDragged, last)
        }
        var inFlight: Error?
        do {
            try expect(canvas.isGeometryGestureActive, "control: the pointer drag is a live geometry gesture")
            let during = try failure(dispatch("agent.open_tile", h1), .targetConflict, "open during a drag")
            try expect(during.message.hasPrefix("gesture_active"), "open during a drag: the reason is gesture_active, got \(during.message)")
            try expect(agentTileIds() == tilesBefore && supervisor.records[h1]?.tileId == nil, "open during a drag: nothing was created")
            try expect(canvas.isGeometryGestureActive, "open during a drag: the user's gesture is still live")
        } catch { inFlight = error }
        try send(.leftMouseUp, last)
        if let inFlight { throw inFlight }
        try expect(!canvas.isGeometryGestureActive, "the drag ended with the mouse-up")
        try expect(worldRect(noteA) != noteBefore, "the user's drag finished: the note moved (\(String(describing: noteBefore)) → \(String(describing: worldRect(noteA))))")
        let later = try result(dispatch("agent.open_tile", h1), "open once the drag is over")
        try expect(later["created"]?.bool == true, "open once the drag is over: the tile is created")
    }

    // B2 · Focus Mode and reading time protect a tile from a close.
    await probe("close refuses a tile open in Focus Mode, and for the reading time after; the protection expires") {
        delegate.helperTileTidyNow = { Date() }
        let opened1 = try result(dispatch("agent.open_tile", h1), "open for Focus Mode")
        guard let t1 = uuid(opened1["tileId"]) else { throw Failure(message: "no tile") }
        try expect(delegate.qaOpenFocusMode(tileId: t1, in: window), "control: Focus Mode is open on the helper's tile")
        let inside = try failure(dispatch("agent.close_tile", h1), .targetConflict, "close a tile open in Focus Mode")
        try expect(inside.message.hasPrefix("focus_mode"), "close in Focus Mode: the reason is focus_mode, got \(inside.message)")
        try expect(canvas.tileRecord(for: t1) != nil && supervisor.records[h1]?.tileId == t1, "close in Focus Mode: the tile is still there and bound")
        delegate.qaCloseFocusMode()
        let after = try failure(dispatch("agent.close_tile", h1), .targetConflict, "close right after Focus Mode")
        try expect(after.message.hasPrefix("recently_used"), "close right after Focus Mode: the person was reading it, got \(after.message)")
        // Reading one tile and moving on to another does not end the protection.
        let opened2 = try result(dispatch("agent.open_tile", h2), "open a second helper to read")
        guard let t2 = uuid(opened2["tileId"]) else { throw Failure(message: "no second tile") }
        try expect(delegate.qaFocusBroker.enterScope(.tile(t2), reason: .tileSpawned), "user: read the second helper")
        try expect(delegate.qaFocusBroker.enterScope(.tile(leadTile), reason: .tileSpawned), "user: move to the lead's tile")
        let moved = try failure(dispatch("agent.close_tile", h2), .targetConflict, "close a tile read a moment ago")
        try expect(moved.message.hasPrefix("recently_used"), "close after reading and moving on: reason recently_used, got \(moved.message)")
        // The protection is a window, not a lock.
        delegate.helperTileTidyNow = { Date().addingTimeInterval(HelperTileUserActivity.recentWindow + 60) }
        _ = try result(dispatch("agent.close_tile", h1), "close after the window")
        _ = try result(dispatch("agent.close_tile", h2), "close the second after the window")
    }

    // B3 · A caller that cancelled gets nothing — above all, no grant.
    await probe("cancellation: a prompt answered after the cancel mints no grant; cancel before and after the effect is honoured") {
        supervisor.workspaceToolsPermission = { .askFirst }
        let leadC = supervisor.spawn(role: nil, prompt: nil, cwd: pbRoot, harness: .claudeCode, model: model, thinking: "low",
                                     projectId: projectPb, projectRoot: pbRoot, displayName: "Second lead")
        try expect(supervisor.setWorkspaceToolsEnabled(agentID: leadC, true) || supervisor.records[leadC]?.workspaceToolsEnabled == true, "setup: tools on")
        _ = try agentTile(for: leadC, in: spawner, scope: zoneBScope)
        let c1 = try await helper("Second lead's helper one", of: leadC, running: false)
        let c2 = try await helper("Second lead's helper two", of: leadC, running: false)
        @MainActor func grantsFor(_ op: WorkspaceAPIOp) -> [WorkspaceToolGrant] { api.qaGrants(for: leadC).filter { $0.operations.contains(op) } }
        let tilesBefore = agentTileIds()
        var cancelled = false
        prompts.removeAll()
        api.approvalHandler = { prompt in prompts.append(prompt); cancelled = true; return .allowForProjectSession }
        let reply = dispatch("agent.open_tile", c1, as: leadC, isCancelled: { cancelled })
        try expect(reply == .cancelled(result: nil), "open cancelled while the prompt was up: expected cancelled, got \(reply)")
        try expect(supervisor.records[c1]?.tileId == nil && agentTileIds() == tilesBefore, "open cancelled at the prompt: no tile")
        try expect(grantsFor(.agentOpenTile).isEmpty, "open cancelled at the prompt: no grant was minted from the answer (\(grantsFor(.agentOpenTile).count))")
        cancelled = false
        api.approvalHandler = { prompt in prompts.append(prompt); return .deny }
        let asked = try failure(dispatch("agent.open_tile", c1, as: leadC), .scopeApprovalRequired, "the same caller asks again")
        try expect(prompts.count == 2 && asked.approvalRequestId == prompts.last?.requestId, "asking again prompts again — nothing is left over from the cancelled request")
        // A real grant, then a cancel BEFORE the effect.
        api.approvalHandler = { prompt in prompts.append(prompt); return .allowForSession }
        let c1Open = try result(dispatch("agent.open_tile", c1, as: leadC), "open with a real grant")
        guard let c1Tile = uuid(c1Open["tileId"]) else { throw Failure(message: "no tile for the second lead's helper") }
        var flip = false
        api._beforeCommitHook = { flip = true }
        let tilesNow = agentTileIds()
        let early = dispatch("agent.open_tile", c2, as: leadC, isCancelled: { flip })
        api._beforeCommitHook = nil
        try expect(early == .cancelled(result: nil), "open cancelled before the effect: expected cancelled, got \(early)")
        try expect(supervisor.records[c2]?.tileId == nil && agentTileIds() == tilesNow, "open cancelled before the effect: no tile")
        // Cancel AFTER the effect: what happened is reported, nothing is presented.
        let applies = canvas.qaViewportApplyCount
        let late = dispatch("agent.open_tile", c2, as: leadC, ["presentation": ["camera": "revealResult"]],
                            isCancelled: { supervisor.records[c2]?.tileId != nil })
        guard case let .cancelled(committed?) = late else { throw Failure(message: "open cancelled after the effect: expected the committed result, got \(late)") }
        try expect(committed["created"]?.bool == true && uuid(committed["tileId"]) == supervisor.records[c2]?.tileId && supervisor.records[c2]?.tileId != nil,
                   "open cancelled after the effect: the result names the tile it made")
        try expect(canvas.qaViewportApplyCount == applies, "open cancelled after the effect: nothing was presented")
        // CLOSE: a cancel while its own prompt is up leaves the tile and mints no close grant.
        var cancelClose = false
        api.approvalHandler = { prompt in prompts.append(prompt); cancelClose = true; return .allowForSession }
        let closeReply = dispatch("agent.close_tile", c1, as: leadC, isCancelled: { cancelClose })
        try expect(closeReply == .cancelled(result: nil), "close cancelled at the prompt: expected cancelled, got \(closeReply)")
        try expect(canvas.tileRecord(for: c1Tile) != nil && supervisor.records[c1]?.tileId == c1Tile, "close cancelled at the prompt: the tile is still there")
        try expect(grantsFor(.agentCloseTile).isEmpty, "close cancelled at the prompt: no grant was minted")
        // With a real close grant, a cancel BEFORE the close's effect leaves the tile.
        api.approvalHandler = { prompt in prompts.append(prompt); return .allowForSession }
        _ = try result(dispatch("agent.close_tile", c1, as: leadC), "close with a real grant")
        try expect(canvas.tileRecord(for: c1Tile) == nil, "close with a real grant: the tile closed")
        guard let c2Tile = supervisor.records[c2]?.tileId else { throw Failure(message: "the second helper lost its tile") }
        var flipClose = false
        api._beforeCommitHook = { flipClose = true }
        let earlyClose = dispatch("agent.close_tile", c2, as: leadC, isCancelled: { flipClose })
        api._beforeCommitHook = nil
        try expect(earlyClose == .cancelled(result: nil) && canvas.tileRecord(for: c2Tile) != nil && supervisor.records[c2]?.tileId == c2Tile,
                   "close cancelled before the effect: expected cancelled with the tile kept, got \(earlyClose)")
        _ = try result(dispatch("agent.close_tile", c2, as: leadC), "close the second helper's tile")
    }

    // B4 · Durability: a save that fails must fail the operation cleanly.
    await probe("a failed binding save fails the open cleanly; a failed close finishes on retry") {
        let tilesBefore = agentTileIds()
        let persistedBefore = Set(try persistedTiles().map(\.id))
        setAgentStoreWritable(false)
        try expectSavesFail()
        let failedOpen = dispatch("agent.open_tile", h1)
        setAgentStoreWritable(true)
        let openError = try failure(failedOpen, .durabilityFailed, "open while the agent store cannot be written")
        try expect(openError.message.contains("durability_failed"), "open that could not save: the message says so, got \(openError.message)")
        try expect(agentTileIds() == tilesBefore && supervisor.records[h1]?.tileId == nil,
                   "open that could not save: no tile is left and the agent is still unbound")
        try expect(Set(try persistedTiles().map(\.id)) == persistedBefore, "open that could not save: canvas.json holds no tile for it")
        try expect(try agentStore().load(id: h1)?.tileId == nil, "open that could not save: the store holds no binding")
        let retried = try result(dispatch("agent.open_tile", h1), "open again once the store is writable")
        guard let tile = uuid(retried["tileId"]) else { throw Failure(message: "no tile on the retry") }
        try expect(retried["created"]?.bool == true && (try agentStore().load(id: h1)?.tileId) == tile, "the retry creates the tile and the store holds its binding")
        // Close: the canvas half commits, the binding save fails.
        setAgentStoreWritable(false)
        try expectSavesFail()
        let failedClose = dispatch("agent.close_tile", h1)
        setAgentStoreWritable(true)
        _ = try failure(failedClose, .durabilityFailed, "close while the agent store cannot be written")
        try expect(canvas.tileRecord(for: tile) == nil && !(try persistedTiles().contains { $0.id == tile }),
                   "close that could not save the binding: the tile itself is gone from the canvas and canvas.json")
        let healed = try result(dispatch("agent.close_tile", h1), "close again once the store is writable")
        try expect(healed["closed"]?.bool == true && supervisor.records[h1]?.tileId == nil && (try agentStore().load(id: h1)?.tileId) == nil,
                   "the retry finishes the close: the record and the store are unbound — got \(healed)")
        try expect(supervisor.isRunning(h1) && supervisor.records[h1]?.archivedAt == nil, "the helper itself was never touched")
    }

    // B5 · The lead's OWN zone, or nothing.
    await probe("open for a lead whose zone is not loaded is refused (zone_unhydrated), never placed in another zone") {
        let remote = supervisor.spawn(role: nil, prompt: nil, cwd: pbRoot, harness: .claudeCode, model: model, thinking: "low",
                                      projectId: projectPb, projectRoot: pbRoot, displayName: "Remote lead")
        try expect(supervisor.setWorkspaceToolsEnabled(agentID: remote, true) || supervisor.records[remote]?.workspaceToolsEnabled == true, "setup: tools on")
        supervisor.attach(agentID: remote, to: hiddenB)
        let remoteHelper = try await helper("Remote lead's helper", of: remote, running: false)
        try expect(canvas.tileRecord(for: hiddenB) == nil && canvas.zoneId(containing: hiddenB) == nil,
                   "control: the remote lead's tile is in a zone that is not loaded")
        let before = agentTileIds()
        let refused = try failure(dispatch("agent.open_tile", remoteHelper, as: remote), .unsupported, "open for a lead in an unloaded zone")
        try expect(refused.message.hasPrefix("zone_unhydrated"), "open for a lead in an unloaded zone: reason zone_unhydrated, got \(refused.message)")
        try expect(supervisor.records[remoteHelper]?.tileId == nil && agentTileIds() == before,
                   "open for a lead in an unloaded zone: no tile was put in any other zone")
    }

    // B6 · A mounted helper that is in no zone (dragged out) is not "unhydrated".
    await probe("a helper's tile in the bare layer is still its tile: open returns it, close closes it") {
        let opened = try result(dispatch("agent.open_tile", h1), "open")
        guard let tile = uuid(opened["tileId"]), let rect = worldRect(tile) else { throw Failure(message: "no tile") }
        let outcome = canvas.applyProgrammaticTileGeometry(
            tileId: tile, in: zoneB, worldFrame: TileFrame(x: 7200, y: 600, width: rect.width, height: rect.height), action: .moveTile)
        guard case .committed = outcome else { throw Failure(message: "control: moving the tile out of its zone did not commit: \(outcome)") }
        try expect(canvas.zoneId(containing: tile) == nil && canvas.tileRecord(for: tile) != nil,
                   "control: the tile is bare — mounted, in no zone")
        let again = try result(dispatch("agent.open_tile", h1), "open for a helper whose tile is bare")
        try expect(uuid(again["tileId"]) == tile && again["created"]?.bool == false, "open: the bare tile is returned, not reported unhydrated: \(again)")
        let closed = try result(dispatch("agent.close_tile", h1), "close a bare tile")
        try expect(closed["closed"]?.bool == true && canvas.tileRecord(for: tile) == nil && supervisor.records[h1]?.tileId == nil,
                   "close: the bare tile is closed: \(closed)")
    }

    // B7 · A lead keeps a few helper tiles open, not all of them.
    await probe("a lead may keep three helper tiles open; the fourth open is refused until one closes") {
        for helperId in [h1, h2, grandchild] { _ = try result(dispatch("agent.open_tile", helperId), "open \(helperId.rawValue)") }
        let fourth = try failure(dispatch("agent.open_tile", stranger), .targetConflict, "the fourth helper tile")
        try expect(fourth.message.hasPrefix("helper_tile_limit") && supervisor.records[stranger]?.tileId == nil,
                   "the fourth open: refused with helper_tile_limit and no tile, got \(fourth.message)")
        let existing = try result(dispatch("agent.open_tile", h1), "open one that is already open")
        try expect(existing["created"]?.bool == false, "an open that only returns an existing tile is never refused by the limit")
        _ = try result(dispatch("agent.close_tile", h1), "close one")
        let room = try result(dispatch("agent.open_tile", stranger), "open once there is room")
        try expect(room["created"]?.bool == true, "closing one makes room for another")
    }

    // B8 · Tidy leaves a tile the lead opened; it still closes one nobody chose.
    await probe("Tidy keeps a finished helper's tile its lead opened and closes one nobody chose") {
        delegate.helperTileTidyGrace = 3600
        delegate.helperTileTidyRetry = 0.05
        finishingHelpers = true
        @MainActor func delegateOne(_ name: String) async throws -> (AgentID, UUID) {
            let key = "tidy-probe-\(name)"
            let reply = api.dispatch(agentId: lead, requestId: key, op: "agent.delegate",
                                     payload: ["task": name, "idempotencyKey": key, "presentation": ["camera": "preserve"]])
            guard case let .result(object) = reply, let child = uuid(object["childAgentId"]).map({ AgentID(rawValue: $0) }) else {
                throw Failure(message: "agent.delegate refused '\(name)': \(reply)")
            }
            guard let tile = supervisor.records[child]?.tileId, canvas.tileRecord(for: tile) != nil else {
                throw Failure(message: "'\(name)': a Free-mode helper gets its tile at delegation: \(object)")
            }
            delegate.wireManagedAgentTile(tile, agentID: child)
            let done = await waitUntil(timeout: 20, pollInterval: 0.02) {
                supervisor.helperResultConfirmedAt(child) != nil && !supervisor.isRunning(child)
            }
            try expect(done, "'\(name)': the helper finished and the lead finished with its result")
            return (child, tile)
        }
        let (chosen, chosenFirstTile) = try await delegateOne("Chosen helper")
        let (unchosen, unchosenTile) = try await delegateOne("Unchosen helper")
        finishingHelpers = false
        // The lead takes the chosen helper's tile off and puts it back: now it is the lead's.
        _ = try result(dispatch("agent.close_tile", chosen), "close the chosen helper's tile")
        let reopened = try result(dispatch("agent.open_tile", chosen), "open the chosen helper's tile")
        guard let chosenTile = uuid(reopened["tileId"]), chosenTile != chosenFirstTile else { throw Failure(message: "the chosen helper got no fresh tile") }
        delegate.helperTileTidyGrace = 0.05
        delegate.sweepFinishedHelperTiles()
        let tidied = await waitUntil(timeout: 20, pollInterval: 0.05) {
            delegate.sweepFinishedHelperTiles()
            return canvas.tileRecord(for: unchosenTile) == nil
        }
        try expect(tidied, "control: Tidy closes the finished helper nobody chose (refusal \(String(describing: delegate.qaHelperTileTidyRefusals[unchosen])))")
        await settle(0.5)
        try expect(canvas.tileRecord(for: chosenTile) != nil && supervisor.records[chosen]?.tileId == chosenTile,
                   "Tidy left the tile its lead opened — refusal \(String(describing: delegate.qaHelperTileTidyRefusals[chosen]))")
        try expect(supervisor.records[chosen]?.archivedAt == nil && delegate.qaHelperTileTidyRefusals[chosen] == "opened by its lead",
                   "the lead-opened helper was not parked in History, and Tidy says why: \(String(describing: delegate.qaHelperTileTidyRefusals[chosen]))")
        delegate.helperTileTidyGrace = 120
    }

    try expect(probeFailures.isEmpty, "review blockers failed:\n" + probeFailures.joined(separator: "\n"))
    print("PASS all review-blocker probes")
}

/// A key, main-capable window the pointer events of the gesture probe are sent to.
private final class HelperTileKeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var isKeyWindow: Bool { true }
}
