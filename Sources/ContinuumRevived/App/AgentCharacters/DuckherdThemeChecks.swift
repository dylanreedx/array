import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

// Plan: .plans/110-agent-characters/README.md › "Duckherd themes as they ship".
//
// `--duckherd-theme-check`: a set shaped like the ones Duckherd users share
// (`AgentCharacterDuckherdFixture`: scale 4, 151 colours, 16 helpers, trimmed
// lead frames up to 111 rows, `shift`, a level by index, `voices`) imports
// through Settings › Agent characters › Character set's own import into a temp app
// support folder, and is selected. Then a real supervisor's lead and three
// helpers, on the production sidebar rows and the lead's tile header at Small,
// Medium and Large: the lead draws its saved automatic icon, each helper draws
// its delegation slot, and the header grows while the sidebar Halo stays fixed.
// Light and dark stills of every size go to
// `qa-runs/agent-characters/duckherd-*` (or `CONTINUUM_DUCKHERD_STILLS_DIR`).
//
// `CONTINUUM_DUCKHERD_THEME_FILE=<file>` also imports that file the same way
// and draws the stills from it: how a real shared set is tried locally without
// committing it.
@MainActor
enum DuckherdThemeChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }

    static func pump(until condition: () -> Bool, timeout: TimeInterval = 3) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    static func run() throws -> String {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("array-duckherd-theme-\(UUID().uuidString)", isDirectory: true)
        let work = root.appendingPathComponent("work", isDirectory: true)
        let imports = root.appendingPathComponent("support/characters", isDirectory: true)
        let incoming = root.appendingPathComponent("incoming", isDirectory: true)
        for folder in [work, imports, incoming] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: root) }
        let suite = "ArrayDuckherdThemeChecks-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = AgentCharacterController.shared
        controller.reduceMotion = { false }
        controller.windowIsVisible = { _ in true }
        controller.importsDirectory = imports
        defaults.set(true, forKey: AgentCharacterConfig.enabledKey)
        // Still poses, so a still shows the same frame every run.
        defaults.set(AgentCharacterConfig.Motion.never.rawValue, forKey: AgentCharacterConfig.motionKey)
        controller.adopt(defaults: defaults)
        AgentCharacterSettingsModel.homeOverrideForChecks = root
        defer { AgentCharacterSettingsModel.homeOverrideForChecks = nil }
        let model = AgentCharacterSettingsModel(defaults: defaults, importsDirectory: imports, home: root)

        // 1. The Duckherd-shaped set imports through Settings' own import.
        let fixtureURL = incoming.appendingPathComponent("\(AgentCharacterDuckherdFixture.id).theme.json")
        try Data(AgentCharacterDuckherdFixture.text().utf8).write(to: fixtureURL)
        model.importTheme(from: fixtureURL)
        try expect(model.problems.isEmpty, "the Duckherd-shaped set imports, got: \(model.problems)")
        try expect(controller.theme?.id == AgentCharacterDuckherdFixture.id, "importing selects it (\(controller.theme?.id ?? "nil"))")
        try expect(fm.fileExists(atPath: imports.appendingPathComponent("\(AgentCharacterDuckherdFixture.id)/\(AgentCharacterImports.fileName)").path),
                   "a read-only copy lands in app support")
        guard let fixture = controller.theme, let fixtureLead = fixture.lead else {
            throw Failure(description: "the imported set has no lead art")
        }
        try expect(fixture.characters.count == 16 && fixture.scale == 4, "16 helpers at scale 4")
        try expect(fixtureLead.width == 112 && fixtureLead.height == 112, "the lead box is 112 x 112, got \(fixtureLead.width) x \(fixtureLead.height)")

        // 2. A real shared set, when one is named for a local run.
        var realTitle: String?
        if let path = ProcessInfo.processInfo.environment["CONTINUUM_DUCKHERD_THEME_FILE"], !path.isEmpty {
            model.importTheme(from: URL(fileURLWithPath: path))
            try expect(model.problems.isEmpty, "\(path) imports, got: \(model.problems)")
            try expect(controller.theme?.id != AgentCharacterDuckherdFixture.id, "the real set is selected")
            realTitle = controller.theme.map { "\($0.title) (\($0.characters.count) helpers, scale \($0.scale), lead \($0.lead?.width ?? 0) x \($0.lead?.height ?? 0))" }
        }

        let sets: [AgentCharacterTheme] = [fixture] + (realTitle != nil ? [controller.theme!] : [])
        var report: [String] = []
        for theme in sets {
            defaults.set(theme.id, forKey: AgentCharacterConfig.themeKey)
            controller.reload()
            try expect(controller.theme?.id == theme.id, "\(theme.id) is shown")
            report.append(try drawPack(theme: theme, defaults: defaults, root: root, work: work))
        }
        return "Duckherd theme checks passed: the Duckherd-shaped set (16 helpers, 151 colours, trimmed lead frames, shift, a level by index, voices) imports through Settings into a temp folder; "
            + report.joined(separator: "; ")
            + (realTitle.map { "; real file imported: \($0)" } ?? "")
    }

    /// A lead with three helpers, on the sidebar and the lead's header, at every size.
    static func drawPack(theme: AgentCharacterTheme, defaults: UserDefaults, root: URL, work: URL) throws -> String {
        let controller = AgentCharacterController.shared
        AgentModelCatalog.shared.resetForQA(snapshot: AgentCatalogQAFixture.claude)
        let support = root.appendingPathComponent("support-\(theme.id)", isDirectory: true)
        let supervisor = AgentSupervisor(
            store: AgentStore(applicationSupportDirectory: support),
            makeRunner: AgentSupervisor.productionRunner,
            submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: support, debounceInterval: 0),
            transcriptStore: AgentTranscriptStore(root: support.appendingPathComponent("transcripts", isDirectory: true)))
        defer { supervisor.stopAll() }
        func spawn(_ name: String, parent: AgentID? = nil) -> AgentID {
            supervisor.spawn(role: nil, prompt: nil, cwd: work, harness: .claudeCode,
                             model: "anthropic/claude-haiku-4-5-20251001", thinking: "low",
                             parentAgentID: parent, displayName: name)
        }
        let leadID = spawn("Lead the release")
        let helpers = [spawn("Fix the sidebar", parent: leadID), spawn("Fix the header", parent: leadID),
                       spawn("Write the notes", parent: leadID)]
        guard let leadIndex = supervisor.records[leadID]?.automaticCharacterIndex,
              theme.characters.indices.contains(leadIndex) else {
            throw Failure(description: "\(theme.id): the lead has no saved automatic icon in this set")
        }

        let tileView = ManagedAgentTileNSView(tile: Tile(
            id: UUID(), kind: .managedAgent, title: "Lead the release",
            frame: TileFrame(x: 0, y: 0, width: 520, height: 200), zPosition: .first,
            runtimeRef: nil, metadata: TileMetadata(launchProfileId: "managed")))
        tileView.frame = NSRect(x: 0, y: 0, width: 520, height: 200)
        let window = NSWindow(contentRect: tileView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = tileView
        window.orderFrontOffscreenForChecks()
        defer { window.orderOut(nil) }
        tileView.attach(agentID: leadID, supervisor: supervisor)
        defer { tileView.detach() }
        let inbox = AgentInboxView(frame: NSRect(x: 0, y: 0, width: 320, height: 420))
        let inboxWindow = NSWindow(contentRect: inbox.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        inboxWindow.contentView = inbox
        inboxWindow.orderFrontOffscreenForChecks()
        defer { inboxWindow.orderOut(nil) }

        let ids = [leadID] + helpers
        func reload() {
            let now = Date()
            let rows = AgentInboxRowBuilder.placingChildrenWithParents(ids.map { id in
                let record = supervisor.records[id]
                let context = AgentRowContext(
                    displayName: record?.displayName, agentKind: .managed, harness: record?.harness?.rawValue,
                    model: record?.model, createdAt: record?.createdAt, parentId: record?.parentAgentID?.rawValue)
                return AgentInboxRowBuilder.row(
                    from: AgentsBoardRow(agentId: id.rawValue, status: .idle, lastSummary: "", recent: [], updatedAt: now,
                                         context: context),
                    record: record, now: now)
            })
            inbox.reload(rows: rows)
            inbox.layoutForQA()
            tileView.layoutSubtreeIfNeeded()
        }
        func showsIcon(_ layer: CharacterSpriteLayer?, index: Int, tone: AgentCharacterAtlas.Appearance) -> Bool {
            guard let layer, let atlas = layer.sprite?.atlas,
                  let expected = controller.atlas(theme: theme, character: index, appearance: tone) else { return false }
            return atlas.frameWidth == theme.frameWidth && atlas.frameHeight == theme.frameHeight
                && (layer.contents as AnyObject?) === expected.image
                && stride(from: 3, to: atlas.pixels.count, by: 4).contains { atlas.pixels[$0] == 255 }
        }

        let stills = ProcessInfo.processInfo.environment["CONTINUUM_DUCKHERD_STILLS_DIR"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("qa-runs/agent-characters")
        try? FileManager.default.createDirectory(at: stills, withIntermediateDirectories: true)
        let firstHelperIndex = theme.hasLead ? 0 : leadIndex + 1
        var sizes: [String] = []
        for size in AgentCharacterConfig.Size.allCases {
            defaults.set(size.rawValue, forKey: AgentCharacterConfig.sizeKey)
            SettingChangeEvent.post(SettingID(rawValue: AgentCharacterConfig.sizeKey))
            let expectedHeader = TileNSView.titleBarHeight * CGFloat(size.factor)
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let tone = appearance == .aqua ? "light" : "dark"
                let atlasAppearance: AgentCharacterAtlas.Appearance = appearance == .aqua ? .light : .dark
                let label = "\(theme.id) at \(size.title) in \(tone)"
                inboxWindow.appearance = NSAppearance(named: appearance)
                window.appearance = NSAppearance(named: appearance)
                reload()
                guard let leadCell = inbox.cellForQA(id: leadID.rawValue) else {
                    throw Failure(description: "\(label): no lead row")
                }
                let leadSprite = leadCell.leadPlateForQA.spriteForQA
                try expect(pump(until: { showsIcon(leadSprite, index: leadIndex, tone: atlasAppearance) }),
                           "\(label): the Halo draws the lead's saved icon \(leadIndex)")
                _ = try SidebarCharacterChecks.haloFrame(in: leadCell, label: label)
                try expect(pump(until: { showsIcon(tileView.qaCharacterLayer, index: leadIndex, tone: atlasAppearance) }),
                           "\(label): the header draws the same lead icon")
                guard let art = tileView.qaArtScale else { throw Failure(description: "\(label): no visible header art") }
                try expect(abs(tileView.naturalTitleBarHeight - expectedHeader) < 0.01,
                           "\(label): the header grows to \(expectedHeader) pt (got \(tileView.naturalTitleBarHeight))")
                try expect(art.perArt * art.backing >= 0.999, "\(label): header art gets at least one device pixel per art pixel")
                for (slot, helper) in helpers.enumerated() {
                    let cell = inbox.cellForQA(id: helper.rawValue)
                    let index = (firstHelperIndex + slot) % theme.characters.count
                    try expect(cell?.characterRectForQA != nil
                               && showsIcon(cell?.characterLayerForQA, index: index, tone: atlasAppearance),
                               "\(label): helper \(slot + 1) draws its delegation icon \(index)")
                }
                try SidebarCharacterChecks.capture(inboxWindow, to: stills.appendingPathComponent("duckherd-\(theme.id)-\(size.rawValue)-sidebar-\(tone).png"))
                try SidebarCharacterChecks.capture(window, to: stills.appendingPathComponent("duckherd-\(theme.id)-\(size.rawValue)-header-\(tone).png"))
            }
            inboxWindow.appearance = nil
            window.appearance = nil
            sizes.append("\(size.title) \(Int(expectedHeader)) pt")
        }
        defaults.removeObject(forKey: AgentCharacterConfig.sizeKey)
        SettingChangeEvent.post(SettingID(rawValue: AgentCharacterConfig.sizeKey))
        return "\(theme.id): lead and 3 helpers draw their assigned icons in the sidebar, with the lead in the tile header at \(sizes.joined(separator: ", ")) in both appearances"
    }
}
