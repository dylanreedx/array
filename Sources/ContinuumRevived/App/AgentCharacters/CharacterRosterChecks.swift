import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import ImageIO
import UniformTypeIdentifiers

// Plan: .plans/118-character-rosters/README.md
//
// `--character-roster-check`: the real Settings import, controller and sidebar
// row, driven on the main thread, with a 964-character image roster. Importing
// the folder as it comes makes ONE set; listing it and selecting it decode no
// image; the agent's character is wanted by the row, comes back nil at once (the
// main thread is not asked to wait), is decoded off the main thread, and then the
// real row draws it. Main-thread decode counts stay at zero throughout.
@MainActor
enum CharacterRosterChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }
    static func pump(until condition: () -> Bool, timeout: TimeInterval = 20) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    static func gif(_ colour: (UInt8, UInt8, UInt8)) throws -> Data {
        let w = 36, h = 36
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil) else {
            throw Failure(description: "no GIF encoder")
        }
        for f in 0..<2 {
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            for y in 12..<h { for x in (6 + f)..<(26 + f) {
                let at = (y * w + x) * 4
                bytes[at] = colour.0; bytes[at + 1] = colour.1; bytes[at + 2] = colour.2; bytes[at + 3] = 255
            } }
            let image = bytes.withUnsafeMutableBytes {
                CGContext(data: $0.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
            }
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw Failure(description: "GIF encode failed") }
        return data as Data
    }

    static func run() throws -> String {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("array-character-roster-\(UUID().uuidString)", isDirectory: true)
        let library = root.appendingPathComponent("support/characters", isDirectory: true)
        let syntheticSource = root.appendingPathComponent("herd", isDirectory: true)
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let walk = try gif((220, 80, 60)), idle = try gif((60, 170, 90)), sleep = try gif((70, 90, 210))
        // `CONTINUUM_ROSTER_SOURCE` points the check at a real roster folder
        // (read only) instead of the synthetic one, to picture and time a real set.
        let realSource = ProcessInfo.processInfo.environment["CONTINUUM_ROSTER_SOURCE"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let source = realSource ?? syntheticSource
        let total = realSource.map { AgentCharacterRoster.characterFolders(in: $0).count } ?? 1025
        for n in 1...total where realSource == nil {
            let folder = syntheticSource.appendingPathComponent(String(format: "%04d-Herd%04d", n, n), isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for (name, bytes) in [("walkR", walk), ("walkL", walk), ("idleR", idle), ("idleL", idle), ("sleep", sleep)] {
                try bytes.write(to: folder.appendingPathComponent(name + ".gif"))
            }
        }

        let suite = "ArrayCharacterRoster-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = AgentCharacterController.shared
        controller.importsDirectory = library
        controller.reduceMotion = { false }
        controller.windowIsVisible = { _ in true }
        defaults.set(true, forKey: AgentCharacterConfig.enabledKey)
        controller.adopt(defaults: defaults)
        let start = AgentCharacterRoster.stats

        // 1. Settings imports the folder as it comes, off the main thread, as one set.
        let model = AgentCharacterSettingsModel(defaults: defaults, importsDirectory: library, home: root)
        let importStarted = Date()
        model.importTheme(from: source)
        try expect(model.message?.hasPrefix("Importing") == true, "the import answers at once, then works: \(model.message ?? "nil")")
        try expect(pump(until: { model.imported.count == 1 }, timeout: 120), "the roster arrives as one set: \(model.imported.count) sets, problems \(model.problems)")
        let importSeconds = Date().timeIntervalSince(importStarted)
        // Cold: the copied index read and parsed from disk, no scan cache.
        let indexStarted = Date()
        let rosterFolder = library.appendingPathComponent(model.imported[0].id, isDirectory: true)
        let coldIndex = (try? Data(contentsOf: rosterFolder.appendingPathComponent(AgentCharacterRoster.manifestFileName)))
            .map { AgentCharacterRoster.parseIndex(data: $0, folder: rosterFolder) }
        let indexSeconds = Date().timeIntervalSince(indexStarted)
        if case let .success(cold)? = coldIndex {
            try expect(cold.characterCount == total, "the cold index lists \(total)")
        } else {
            throw Failure(description: "the copied roster index parses")
        }
        let indexed = AgentCharacterImports.list(in: library)
        try expect(indexed.count == 1 && (indexed[0].artSource as? AgentCharacterRosterSource)?.residentCount == 0,
                   "after loading the index, 0 characters are decoded")
        let set = model.imported[0]
        try expect(set.characterCount == total && set.isLazy, "one lazy set of \(total), got \(set.characterCount)")
        try expect(model.cards.contains { $0.detail.hasPrefix("\(total) icons") }, "its card says \(total) icons: \(model.cards.map(\.detail))")
        try expect(model.selectedID == set.id, "an imported set is selected")

        // 2. Showing it decoded no image anywhere.
        try expect(pump(until: { controller.theme?.id == set.id }), "the controller shows the roster")
        try expect(controller.theme?.isLazy == true, "the controller holds the index, not the art")
        try expect(AgentCharacterRoster.stats.imagesDecoded == start.imagesDecoded, "import, listing and selecting decoded no image: \(AgentCharacterRoster.stats)")

        // 3. An agent is assigned a character; the main thread is never asked to wait.
        let agent = UUID()
        guard let assignment = controller.assignment(for: agent), assignment.index >= 0, assignment.index < total else {
            throw Failure(description: "the agent gets a character index")
        }
        var changed = 0
        let observer = NotificationCenter.default.addObserver(forName: AgentCharacterController.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { changed += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let appearance = AgentCharacterAtlas.Appearance.dark
        try expect(controller.atlas(for: agent, appearance: appearance) == nil, "the first ask answers nil rather than decoding on the main thread")
        try expect(AgentCharacterRoster.stats.onMainImagesDecoded == 0, "nothing was decoded on the main thread by asking")
        try expect(pump(until: { controller.atlas(for: agent, appearance: appearance) != nil }), "the character arrives")
        try expect(changed > 0, "surfaces were told to redraw when it arrived")
        let loaded = AgentCharacterRoster.stats
        try expect(loaded.characterLoads - start.characterLoads == 1, "one character loaded for one agent: \(loaded.characterLoads - start.characterLoads)")
        try expect(realSource != nil || loaded.imagesDecoded - start.imagesDecoded == 10, "five GIFs of two frames: \(loaded.imagesDecoded - start.imagesDecoded)")
        try expect(loaded.onMainLoads == 0 && loaded.onMainImagesDecoded == 0, "main-thread loads \(loaded.onMainLoads), decodes \(loaded.onMainImagesDecoded)")
        let first = controller.atlas(for: agent, appearance: appearance)
        try expect(first === controller.atlas(for: agent, appearance: appearance), "the atlas is shared, built once")

        // 4. The real sidebar row draws it.
        let now = Date()
        let row = AgentInboxRow(id: agent, title: "Roster agent", projectName: "Array", state: .working,
                                model: "claude-opus-5-5", createdAt: now,
                                characterActivity: AgentCharacterActivity(action: .type, lastOutputAt: now))
        let inbox = AgentInboxView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        let window = NSWindow(contentRect: inbox.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = inbox
        window.orderFrontOffscreenForChecks()
        defer { window.orderOut(nil) }
        inbox.reload(rows: [row])
        inbox.layoutForQA()
        let drawn = controller.atlas(for: agent, appearance: AgentCharacterController.appearance(of: inbox))
        try expect(pump(until: { inbox.layoutForQA(); return inbox.cellForQA(id: agent)?.characterLayerForQA.contents as AnyObject? === drawn?.image }),
                   "the sidebar row draws the roster character")

        // 5. The Settings preview shows a bounded grid, built off the main thread.
        let grid = AgentCharacterPreviewGridView(theme: set)
        try expect(grid.sprites.count == AgentCharacterPreviewGridView.maximumRows * AgentCharacterPreviewGridView.columns.count,
                   "the preview shows \(AgentCharacterPreviewGridView.maximumRows) rows of \(total), got \(grid.sprites.count) sprites")
        let gridWindow = NSWindow(contentRect: grid.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        gridWindow.contentView = grid
        gridWindow.orderFrontOffscreenForChecks()
        defer { gridWindow.orderOut(nil) }
        grid.layoutSubtreeIfNeeded()
        grid.apply()
        try expect(pump(until: { grid.sprites.allSatisfy { $0.contents != nil } }), "every preview cell draws")
        try expect(AgentCharacterRoster.stats.onMainImagesDecoded == 0, "the preview decoded nothing on the main thread")

        // 5b. N agents decode N characters, whatever the set's size.
        let agents = (0..<6).map { _ in UUID() }
        let distinct = Set(agents.compactMap { controller.assignment(for: $0)?.index } + [assignment.index])
        let beforeAgents = AgentCharacterRoster.stats.characterLoads
        let rss0 = Self.residentBytes()
        for agent in agents { _ = controller.atlas(for: agent, appearance: appearance) }
        try expect(pump(until: { agents.allSatisfy { controller.atlas(for: $0, appearance: appearance) != nil } }), "every agent's character arrives")
        let decodedForAgents = AgentCharacterRoster.stats.characterLoads - beforeAgents
        // The preview grid may already hold some of them; nothing beyond theirs is decoded.
        let wanted = distinct.subtracting([assignment.index]).count
        try expect(decodedForAgents <= wanted,
                   "\(agents.count) more agents decoded only their own characters: \(decodedForAgents) for \(wanted) new")
        try expect(AgentCharacterRoster.stats.onMainImagesDecoded == 0, "agents' characters decoded off the main thread")
        let perCharacterKB = (Self.residentBytes() - rss0) / 1024 / max(1, decodedForAgents)

        // 5c. The real Settings page with the set selected, in both appearances.
        let stillsOut = ProcessInfo.processInfo.environment["CONTINUUM_ROSTER_STILLS_OUT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("qa-runs/agent-characters", isDirectory: true)
        try? fm.createDirectory(at: stillsOut, withIntermediateDirectories: true)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let label = appearance == .aqua ? "light" : "dark"
            let settings = SettingsModel(defaults: defaults, navKeymap: .default)
            let fixture = SettingsFixtureWindow(model: settings, size: NSSize(width: 1_100, height: 1_100),
                                                appearance: NSAppearance(named: appearance))
            defer { fixture.tearDown() }
            fixture.show(paneID: "agentCharacters")
            if let entry = fixture.model.entries().first(where: { $0.anchor == "custom.agentCharacters" }) {
                fixture.model.reveal(entry)
                _ = pump(until: { fixture.settle(0.05); return fixture.model.highlightedEntryID == nil })
                fixture.settle(0.65) // The reveal highlight's fade has finished.
            }
            let pane = try FoundCharacterThemesChecks.pane(fixture)
            try expect(pump(until: {
                fixture.settle(0.05)
                return fixture.descendants(AgentCharacterCardArtView.self).contains { $0.accessibilityIdentifier().hasSuffix("." + set.id) && $0.art != nil }
            }, timeout: 60), "\(label): the roster's card draws its characters: \(fixture.descendants(AgentCharacterCardArtView.self).map { ($0.accessibilityIdentifier(), $0.art != nil, $0.visibleRect.isEmpty) })")
            try SidebarCharacterChecks.capture(fixture.window, to: stillsOut.appendingPathComponent("agent-icons-\(set.id)-\(label).png"))
            let clip = pane.contentView
            let end = (pane.documentView?.bounds.height ?? 0) - clip.bounds.height
            clip.scroll(to: NSPoint(x: 0, y: max(0, end)))
            pane.reflectScrolledClipView(clip)
            fixture.settle(0.3)
            guard let shown = fixture.descendants(AgentCharacterPreviewGridView.self).first else {
                throw Failure(description: "\(label): the every-state grid did not render")
            }
            try expect(shown.sprites.count == AgentCharacterPreviewGridView.maximumRows * AgentCharacterPreviewGridView.columns.count,
                       "\(label): the page's grid is bounded at \(AgentCharacterPreviewGridView.maximumRows) rows")
            try expect(pump(until: { fixture.settle(0.05); return shown.sprites.allSatisfy { $0.contents != nil } }, timeout: 60),
                       "\(label): every grid cell draws")
            try SidebarCharacterChecks.capture(fixture.window, to: stillsOut.appendingPathComponent("agent-icons-\(set.id)-grid-\(label).png"))
        }
        try expect(AgentCharacterRoster.stats.onMainImagesDecoded == 0, "the Settings page decoded nothing on the main thread")
        let resident = (controller.theme?.artSource as? AgentCharacterRosterSource)?.residentCount ?? -1
        try expect(resident >= 0 && resident <= AgentCharacterRosterSource.cacheCapacity, "resident characters stay bounded: \(resident)")
        let timing = String(format: "import %.2fs, cold index load %.1f ms, ~%d KB per decoded character, %d resident", importSeconds, indexSeconds * 1000, perCharacterKB, resident)

        // 6. Removing it falls back to the ducks and deletes the copy.
        model.remove(id: set.id)
        try expect(pump(until: { controller.theme?.id == AgentCharacterBundled.themeID }), "removing the set falls back to the ducks")
        try expect(!fm.fileExists(atPath: library.appendingPathComponent(set.id).path), "the copy is deleted")
        return "character roster check passed: \(total) characters, one loaded for one agent and one per further agent, 0 on the main thread, stills in \(stillsOut.path); \(timing)"
    }

    /// This process's resident memory, in bytes.
    static func residentBytes() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.resident_size) : 0
    }
}
