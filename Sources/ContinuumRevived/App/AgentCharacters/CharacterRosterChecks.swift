import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import ImageIO
import UniformTypeIdentifiers

// Plan: .plans/118-character-rosters/README.md
//
// `--character-roster-check`: the real Settings import, controller and sidebar
// row with a 1,025-character image roster. The Settings browser and tile's
// icon picker expose the whole set with search and a viewport of live rows.
// Main-thread image decodes stay at zero throughout.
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
        // The synthetic pack exercises every row at a size that keeps the full
        // sweep cheap enough for the offline matrix.
        let w = 20, h = 20
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil) else {
            throw Failure(description: "no GIF encoder")
        }
        for f in 0..<2 {
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            for y in 6..<h { for x in (3 + f)..<(15 + f) {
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
        try expect(total > ChoiceListView.virtualizationThreshold, "the witness needs a roster large enough to virtualize")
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
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = inbox
        window.orderFrontOffscreenForChecks()
        defer { window.orderOut(nil) }
        inbox.reload(rows: [row])
        inbox.layoutForQA()
        try expect(pump(until: {
            inbox.layoutForQA()
            guard let drawn = controller.atlas(for: agent, appearance: appearance),
                  let cell = inbox.cellForQA(id: agent) else { return false }
            let layer = cell.leadPlateShownForQA ? cell.leadPlateForQA.spriteForQA : cell.characterLayerForQA
            return (layer.contents as AnyObject?) === drawn.image
        }), "the sidebar row draws the roster character")

        // N agents decode only their characters, whatever the set's size.
        let agents = (0..<6).map { _ in UUID() }
        let distinct = Set(agents.compactMap { controller.assignment(for: $0)?.index } + [assignment.index])
        let beforeAgents = AgentCharacterRoster.stats.characterLoads
        let rss0 = Self.residentBytes()
        for agent in agents { _ = controller.atlas(for: agent, appearance: appearance) }
        try expect(pump(until: { agents.allSatisfy { controller.atlas(for: $0, appearance: appearance) != nil } }), "every agent's character arrives")
        let decodedForAgents = AgentCharacterRoster.stats.characterLoads - beforeAgents
        // Multiple agents can hash to the same character.
        let wanted = distinct.subtracting([assignment.index]).count
        try expect(decodedForAgents <= wanted,
                   "\(agents.count) more agents decoded only their own characters: \(decodedForAgents) for \(wanted) new")
        try expect(AgentCharacterRoster.stats.onMainImagesDecoded == 0, "agents' characters decoded off the main thread")
        let perCharacterKB = (Self.residentBytes() - rss0) / 1024 / max(1, decodedForAgents)

        // Scroll every icon through the Settings browser's production viewport.
        let browser = AgentCharacterBrowserView(theme: set)
        let grid = browser.grid
        try expect(grid.browsed && grid.shown.count == total, "the browser shows all \(total), got \(grid.shown.count)")
        let browserWindow = NSWindow(contentRect: browser.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        browserWindow.contentView = browser
        browserWindow.orderFrontOffscreenForChecks()
        defer { browserWindow.orderOut(nil) }
        browserWindow.contentView?.layoutSubtreeIfNeeded()
        let clip = browser.scrollView.contentView
        let rowHeight = AgentCharacterPreviewGridView.rowHeight(set)
        try expect(clip.bounds.height > rowHeight, "the browser has a scrollable viewport")
        let screenful = Int(ceil(clip.bounds.height / rowHeight))
        let rowCap = screenful + 2 * AgentCharacterPreviewGridView.overscan + 1
        guard let rosterSource = set.artSource as? AgentCharacterRosterSource else {
            throw Failure(description: "the browser uses the roster cache")
        }

        func scroll(to y: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: y))
            browser.scrollView.reflectScrolledClipView(clip)
            browser.layoutSubtreeIfNeeded()
        }

        // Overlap viewports by one row and count only centers within the clip.
        var seen = Set<Int>()
        var worstResident = 0, worstHeld = 0, mostRows = 0
        let bottom = max(0, grid.frame.height - clip.bounds.height)
        let stops = Array(stride(from: CGFloat.zero, to: bottom, by: clip.bounds.height - rowHeight)) + [bottom]
        let firstCenter = (AgentCharacterPreviewGridView.gap + rowHeight) / 2
        for y in stops {
            scroll(to: y)
            try expect(abs(clip.bounds.minY - y) < 1, "the viewport reached scroll offset \(Int(y))")
            let first = max(0, Int(ceil((y - firstCenter) / rowHeight)))
            let last = min(total - 1, Int(floor((y + clip.bounds.height - firstCenter) / rowHeight)))
            let visible = Set(first...last)
            let draws = pump(until: {
                let sprites = grid.sprites
                let built = grid.builtCharacters
                return visible.isSubset(of: Set(built))
                    && sprites.count == built.count * AgentCharacterPreviewGridView.columns.count
                    && sprites.allSatisfy { $0.contents != nil }
            }, timeout: 30)
            try expect(draws, "the visible rows at \(Int(y)) draw: expected \(first)...\(last), built \(grid.builtCharacters)")
            seen.formUnion(visible)
            worstResident = max(worstResident, rosterSource.residentCount)
            worstHeld = max(worstHeld, grid.heldPictures)
            mostRows = max(mostRows, grid.builtCharacters.count)
        }
        try expect(seen.count == total, "scrolling shows every icon: \(seen.count) of \(total)")
        try expect(mostRows <= rowCap, "at most \(rowCap) rows were built, got \(mostRows)")
        try expect(worstResident <= AgentCharacterRosterSource.cacheCapacity,
                   "decoded characters stayed at or under \(AgentCharacterRosterSource.cacheCapacity): worst \(worstResident)")
        try expect(worstHeld <= AgentCharacterArtQueue.defaultCapacity,
                   "held pictures stayed at or under \(AgentCharacterArtQueue.defaultCapacity): \(worstHeld)")

        // A fling queues pictures only at its destination, except decodes already underway.
        scroll(to: 0)
        try expect(pump(until: { grid.builtCharacters.first == 0 && grid.sprites.allSatisfy { $0.contents != nil } }), "back at the top")
        let beforeFling = AgentCharacterRoster.stats.characterLoads
        for y in stops { scroll(to: y) }
        try expect(pump(until: {
            grid.builtCharacters.last == total - 1 && grid.sprites.allSatisfy { $0.contents != nil }
        }, timeout: 30), "the last row draws after a fling")
        let flingLoads = AgentCharacterRoster.stats.characterLoads - beforeFling
        try expect(flingLoads <= rowCap + AgentCharacterArtQueue.concurrency,
                   "a fling through \(total) rows decoded \(flingLoads) icons")

        // The field changes the list, scroll position, and presentation count.
        let query = realSource == nil ? "rD09" : set.characterNames[total / 2]
        let matches = set.characterNames.indices.filter {
            set.characterNames[$0].range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        func search(_ text: String, in browser: AgentCharacterBrowserView) {
            browser.searchField.stringValue = text
            browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: browser.searchField))
        }
        search("  \(query)  ", in: browser)
        try expect(matches.count > 0 && matches.count < total && grid.shown == matches,
                   "search shows the \(matches.count) matching icons, got \(grid.shown.count)")
        try expect(clip.bounds.minY == 0, "a new search scrolls to the first match")
        try expect(browser.resultCount.stringValue == "\(matches.count) of \(AgentCharacterCopy.count(total))",
                   "the result count reflects the search: \(browser.resultCount.stringValue)")
        let matchingNames = Set(matches.map { set.characterNames[$0] })
        try expect(pump(until: {
            !grid.builtNames.isEmpty && Set(grid.builtNames).isSubset(of: matchingNames)
        }), "every built row matches the search: \(grid.builtNames.prefix(4))")
        search("", in: browser)
        try expect(grid.shown.count == total && browser.resultCount.stringValue == AgentCharacterCopy.count(total),
                   "clearing the search shows every icon again")
        try expect(AgentCharacterRoster.stats.onMainImagesDecoded == 0, "the browser decoded nothing on the main thread")

        print("Roster viewport: \(seen.count) icons drawn, peak \(mostRows) rows, "
            + "\(worstResident) decoded characters, \(worstHeld) held atlases, \(flingLoads) loads on fling.")

        let inlineNames = Array(set.characterNames.prefix(16))
        let inlineTheme = AgentCharacterTheme(id: set.id, title: set.title, scale: set.scale,
                                              frameWidth: set.frameWidth, frameHeight: set.frameHeight,
                                              characterNames: inlineNames, source: rosterSource)
        let inline = AgentCharacterBrowserView(theme: inlineTheme)
        try expect(inline.grid.superview === inline && inline.grid.builtNames == inlineNames,
                   "small sets show every row directly in the Settings pane")
        let inlineQuery = inlineNames[0]
        search(inlineQuery, in: inline)
        let inlineMatches = inlineNames.filter {
            $0.range(of: inlineQuery, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        try expect(inline.grid.builtNames == inlineMatches, "small sets also filter their rows by name")

        // The tile's own Icon command opens the shared list and writes a real pick.
        let pickerFixture = IconPickerFixture(root: root, defaults: defaults)
        defer { pickerFixture.tearDown() }
        let (picker, list, content) = try pickerFixture.open(appearance: .darkAqua)
        try expect(list.items.map(\.title) == ["Automatic"] + set.characterNames, "the tile offers Automatic and every icon")
        try expect(list.isVirtualized && !list.qaBuiltRowIDs.isEmpty && list.qaBuiltRowIDs.count < 32,
                   "the picker builds one viewport of \(total + 1) rows, got \(list.qaBuiltRowIDs.count)")
        try expect(pump(until: { list.qaRowsWithArt >= 5 }), "picker rows draw their icons")
        list.perform(.last)
        try expect(list.qaBuiltRowIDs.contains("\(total - 1)") && list.qaFocusedRowIsVisible,
                   "keyboard End reaches the last icon and scrolls its row into view")

        try expect(pump(until: { list.qaRowsWithArt > 0 }), "the last picker viewport draws its icons")
        try expect(pickerFixture.tile.characterPickerHeldPicturesForQA <= AgentCharacterRosterSource.cacheCapacity,
                   "the picker keeps at most \(AgentCharacterRosterSource.cacheCapacity) decoded atlases")
        let chosen = realSource == nil ? "Herd0025" : set.characterNames[total / 2]
        try applySearch(chosen.lowercased(), to: content)
        let matching = set.characterNames.filter { $0.localizedCaseInsensitiveContains(chosen) }
        try expect(!matching.isEmpty && matching.count < total && list.items.map(\.title) == matching,
                   "picker search lists the matching names, got \(list.items.map(\.title).prefix(4))")
        try expect(pump(until: { list.qaRowsWithArt > 0 }), "the search results draw their icons")
        try applySearch("no-such-icon-in-the-fixture", to: content)
        try expect(list.items.isEmpty && list.qaBuiltRowIDs.isEmpty, "a search with no matches removes the old rows")
        try applySearch("", to: content)
        try expect(list.items.count == total + 1 && list.qaBuiltRowIDs.count < 32, "clearing restores the virtual list")
        try applySearch(chosen, to: content)
        guard let choice = list.items.first(where: { $0.title == chosen }) else {
            throw Failure(description: "the chosen icon is in the matches")
        }
        list.choose(id: choice.id)
        let savedCharacter = try pickerFixture.savedCharacter()
        try expect(picker.panel == nil && savedCharacter == chosen,
                   "choosing a filtered icon closes the picker and persists its name")

        let (_, automatic, _) = try pickerFixture.open(appearance: .darkAqua)
        try expect(automatic.selectedID == choice.id, "the picker reopens with the saved choice selected")
        automatic.choose(id: "")
        try expect(try pickerFixture.savedCharacter() == nil, "Automatic clears the saved choice")

        // Verify that an ordinary command list can use the same search and
        // virtualization without supplying sprite art.
        let plainItems = set.characterNames.enumerated().map { ChoiceItem(id: String($0.offset), title: $0.element) }
        let plainPicker = ChoicePopoverController()
        plainPicker.present(items: plainItems, selectedID: nil,
                            layout: .commands(CommandPopoverLayout(maximumVisibleRows: 8, searchable: true)),
                            anchor: pickerFixture.tile.bounds, relativeTo: pickerFixture.tile,
                            placementFrame: pickerFixture.window.frame, takesFocus: false, onSelection: { _ in })
        defer { plainPicker.dismiss() }
        guard let plain = plainPicker.listView, let plainContent = plainPicker.surfaceView as? CommandPopoverContentView else {
            throw Failure(description: "a generic choice can open a searchable list")
        }
        plainContent.layoutSubtreeIfNeeded()
        try expect(plain.isVirtualized && !plain.qaBuiltRowIDs.isEmpty && plain.qaBuiltRowIDs.count < 32,
                   "a long generic list only materializes viewport rows")
        try applySearch(chosen, to: plainContent)
        try expect(plain.items.map(\.title) == matching && !plain.qaBuiltRowIDs.isEmpty,
                   "generic search filters the displayed rows without art")
        plainPicker.dismiss()

        // Render the real Settings page and tile picker in both appearances.
        let stillsOut = ProcessInfo.processInfo.environment["CONTINUUM_ROSTER_STILLS_OUT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("qa-runs/agent-characters", isDirectory: true)
        try fm.createDirectory(at: stillsOut, withIntermediateDirectories: true)
        AgentCharacterSettingsModel.homeOverrideForChecks = root
        defer { AgentCharacterSettingsModel.homeOverrideForChecks = nil }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let label = appearance == .aqua ? "light" : "dark"
            let settings = SettingsModel(defaults: defaults, navKeymap: .default)
            let fixture = SettingsFixtureWindow(model: settings, size: NSSize(width: 1_100, height: 1_100),
                                                appearance: NSAppearance(named: appearance))
            defer { fixture.tearDown() }
            fixture.show(paneID: "agentCharacters")
            var renderedPane: NSScrollView?
            let loaded = pump(until: {
                fixture.settle(0.05)
                renderedPane = try? FoundCharacterThemesChecks.pane(fixture)
                return renderedPane != nil && settings.agentCharacters.previewTheme?.id == set.id
            })
            guard loaded, let pane = renderedPane else {
                throw Failure(description: "\(label): Settings did not load the selected roster")
            }
            let clip = pane.contentView
            func scrollPane(to y: CGFloat) {
                let end = max(0, (pane.documentView?.bounds.height ?? 0) - clip.bounds.height)
                clip.scroll(to: NSPoint(x: 0, y: min(y, end)))
                pane.reflectScrolledClipView(clip)
                fixture.settle(0.15)
            }
            // SwiftUI realizes the Settings form and its card rows as they enter the viewport.
            let cardID = "ArrayAgentCharacterCardArt." + set.id
            var rosterCard: AgentCharacterCardArtView?
            for _ in 0..<12 {
                rosterCard = fixture.descendants(AgentCharacterCardArtView.self).first {
                    $0.accessibilityIdentifier() == cardID && !$0.visibleRect.isEmpty
                }
                if rosterCard != nil { break }
                scrollPane(to: clip.bounds.minY + clip.bounds.height / 2)
            }
            try expect(pump(until: { rosterCard?.art != nil }),
                       "\(label): the imported roster card draws when scrolled into view")
            var shownBrowser: AgentCharacterBrowserView?
            let browserVisible = pump(until: {
                scrollPane(to: .greatestFiniteMagnitude)
                shownBrowser = fixture.descendants(AgentCharacterBrowserView.self).first {
                    $0.grid.theme.id == set.id && !$0.visibleRect.isEmpty
                }
                return shownBrowser != nil
            })
            guard browserVisible, let shownBrowser else {
                throw Failure(description: "\(label): the page shows no icon browser for a set of \(total)")
            }
            let shown = shownBrowser.grid
            try expect(shown.shown.count == total, "\(label): Settings lists all \(total) icons, got \(shown.shown.count)")
            // Type into the page's own search field, then scroll its results.
            let stillQuery = realSource == nil ? "rd05" : "ar"
            let searchField = shownBrowser.searchField
            searchField.stringValue = stillQuery
            shownBrowser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: searchField))
            let wantedCount = set.characterNames.filter { $0.range(of: stillQuery, options: [.caseInsensitive, .diacriticInsensitive]) != nil }.count
            try expect(pump(until: { fixture.settle(0.05); return shown.shown.count == wantedCount }),
                       "\(label): typing \"\(stillQuery)\" narrows Settings to \(wantedCount), got \(shown.shown.count)")
            // Scroll the grid to the middle of what the search kept.
            let inner = shownBrowser.scrollView.contentView
            let midOffset = (shown.frame.height - inner.bounds.height) / 2
            try expect(midOffset > 0, "\(label): the filtered grid has a middle viewport")
            inner.scroll(to: NSPoint(x: 0, y: midOffset))
            shownBrowser.scrollView.reflectScrolledClipView(inner)
            let middleIcon = shown.shown[wantedCount / 2]
            try expect(pump(until: {
                fixture.settle(0.05)
                return abs(inner.bounds.minY - midOffset) < 1 && shown.builtCharacters.contains(middleIcon)
                    && shown.sprites.allSatisfy { $0.contents != nil }
            }, timeout: 30), "\(label): the middle of the filtered grid draws")
            try SidebarCharacterChecks.capture(fixture.window, to: stillsOut.appendingPathComponent("agent-icons-\(set.id)-grid-\(label).png"))

            let (still, stillList, stillContent) = try pickerFixture.open(appearance: appearance)
            defer { still.dismiss() }
            try applySearch(stillQuery, to: stillContent)
            let results = stillList.items.filter { $0.title.localizedCaseInsensitiveContains(stillQuery) }
            try expect(results.count == wantedCount && stillList.items.count == wantedCount,
                       "\(label): the tile picker has the same \(wantedCount) matches")
            try expect(pump(until: {
                !stillList.qaBuiltRowIDs.isEmpty && stillList.qaRowsWithArt >= min(9, stillList.qaBuiltRowIDs.count)
            }, timeout: 30),
                       "\(label): the picker draws the filtered art (\(stillList.qaRowsWithArt))")
            guard let panel = still.panel else { throw Failure(description: "\(label): the picker closed before capture") }
            try SidebarCharacterChecks.capture(panel, to: stillsOut.appendingPathComponent("agent-icons-\(set.id)-picker-\(label).png"))
        }
        try expect(AgentCharacterRoster.stats.onMainImagesDecoded == 0, "the Settings page decoded nothing on the main thread")
        let resident = (controller.theme?.artSource as? AgentCharacterRosterSource)?.residentCount ?? -1
        try expect(resident >= 0 && resident <= AgentCharacterRosterSource.cacheCapacity, "resident characters stay bounded: \(resident)")
        let timing = String(format: "import %.2fs, cold index load %.1f ms, ~%d KB per decoded character, %d resident", importSeconds, indexSeconds * 1000, perCharacterKB, resident)

        // 6. Removing it falls back to the ducks and deletes the copy.
        model.remove(id: set.id)
        try expect(pump(until: { controller.theme?.id == AgentCharacterBundled.themeID }), "removing the set falls back to the ducks")
        try expect(!fm.fileExists(atPath: library.appendingPathComponent(set.id).path), "the copy is deleted")
        return "character roster check passed: \(total) characters, all \(seen.count) scrolled, "
            + "peak \(mostRows) grid rows, \(worstResident) decoded characters and \(worstHeld) held atlases, "
            + "\(flingLoads) character loads on fling, 0 main-thread decodes; "
            + "picker searches, draws and persists; stills in \(stillsOut.path); \(timing)"
    }

    private static func applySearch(_ query: String, to content: CommandPopoverContentView) throws {
        guard let field = content.searchField else { throw Failure(description: "picker search field missing") }
        field.stringValue = query
        content.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        content.layoutSubtreeIfNeeded()
    }

    @MainActor
    private final class IconPickerFixture {
        let window: NSWindow
        let tile: ManagedAgentTileNSView
        let supervisor: AgentSupervisor
        let agentID: AgentID
        let store: AgentStore

        init(root: URL, defaults: UserDefaults) {
            let support = root.appendingPathComponent("picker-support", isDirectory: true)
            store = AgentStore(applicationSupportDirectory: support)
            supervisor = AgentSupervisor(
                store: store,
                makeRunner: { _ in ScriptedAgentRunner(script: []) },
                submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: support),
                transcriptStore: AgentTranscriptStore(root: support.appendingPathComponent("transcripts")))
            let tileID = UUID()
            agentID = supervisor.spawn(role: nil, prompt: nil, cwd: root, harness: .claudeCode,
                                       model: "fixture/icon-picker", thinking: "medium", tileId: tileID,
                                       displayName: "Icon picker witness")
            tile = ManagedAgentTileNSView(tile: Tile(
                id: tileID, kind: .managedAgent, title: "Icon picker witness",
                frame: TileFrame(x: 0, y: 0, width: 600, height: 600), zPosition: .first,
                runtimeRef: nil, metadata: TileMetadata(launchProfileId: "managed")))
            tile.frame = NSRect(x: 0, y: 0, width: 600, height: 600)
            tile.identityStyleDefaults = defaults
            tile.presentsCharacterPickerOffscreenForQA = true
            window = NSWindow(contentRect: tile.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = tile
            window.orderFrontOffscreenForChecks()
            tile.attach(agentID: agentID, supervisor: supervisor)
        }

        func open(appearance: NSAppearance.Name) throws -> (ChoicePopoverController, ChoiceListView, CommandPopoverContentView) {
            window.appearance = NSAppearance(named: appearance)
            tile.layoutSubtreeIfNeeded()
            let menu = tile.titleBarContextMenuForQA()
            guard let item = menu.items.first(where: { $0.identifier?.rawValue == "agentTile.character" }),
                  let action = item.action, NSApp.sendAction(action, to: item.target, from: item),
                  pump(until: { tile.characterPickerForQA?.panel != nil }),
                  let picker = tile.characterPickerForQA, let list = picker.listView,
                  let content = picker.surfaceView as? CommandPopoverContentView else {
                throw Failure(description: "the tile's Icon command opens a searchable shared list")
            }
            content.layoutSubtreeIfNeeded()
            return (picker, list, content)
        }

        func savedCharacter() throws -> String? {
            try store.load(id: agentID)?.characterName
        }

        func tearDown() {
            tile.characterPickerForQA?.dismiss()
            tile.detach()
            window.orderOut(nil)
            supervisor.stopAll()
        }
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
