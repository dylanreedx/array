import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

// Plan: .plans/110-agent-characters/README.md, slice 4.
//
// `--sidebar-character-check`, on the real `AgentInboxView` in Aqua and Dark Aqua:
// The lead's Halo plate and the helper's left-column sprite clear every label.
// The right-side provider mark fades under hover while the Halo stays visible.
// Helper marks share the lead's trailing edge and tint.
// Recycled cells keep the right character. Scrolling lays out the same number
// of rows with characters on and off. Occlusion holds the sprites still and
// turning characters off removes them. Captures go to qa-runs/agent-characters.
@MainActor
enum SidebarCharacterChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }

    static let now = Date(timeIntervalSinceReferenceDate: 820_000_000)
    static func id(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "1D000000-0000-4000-8000-%012X", value))!
    }

    static func stillsRows() -> [AgentInboxRow] {
        func row(_ n: Int, _ title: String, _ state: InboxState, model: String, branch: String? = nil,
                 action: AgentCharacterLoop? = nil, outcome: AgentTerminalOutcome? = nil, unread: Bool = false,
                 quiet: TimeInterval = 5) -> AgentInboxRow {
            let ended = now.addingTimeInterval(-600)
            return AgentInboxRow(
                id: id(n), title: title, projectName: "Array", directoryName: "Array", state: state, model: model,
                branch: branch, elapsed: state == .working ? 250 : nil,
                elapsedStartedAt: state == .working ? now.addingTimeInterval(-250) : nil,
                lastActiveAt: ended, createdAt: now.addingTimeInterval(-Double(1000 - n)),
                terminalEvent: outcome.map { AgentTerminalEvent(sequence: 1, turnID: "t", outcome: $0, endedAt: ended) },
                terminalIsUnread: unread,
                characterActivity: AgentCharacterActivity(
                    action: action, lastOutputAt: now.addingTimeInterval(-quiet), promptSentAt: now.addingTimeInterval(-300),
                    endedAt: outcome == nil ? nil : ended,
                    outcome: outcome.map { $0 == .succeeded ? .succeeded : .failed }))
        }
        return [
            row(1, "Rework the sign-in screen", .working, model: "claude-opus-5-5", branch: "agent/sign-in", action: .type),
            row(2, "Find every caller of saveCanvas", .working, model: "gpt-5.5", action: .dabble),
            row(3, "Run the release matrix", .working, model: "pi/kimi-k2", action: .run),
            row(4, "Delete the stale benches", .approval, model: "claude-sonnet-5-5"),
            row(5, "Fix the zoom stutter", .failed, model: "gpt-5.5", branch: "agent/zoom", outcome: .failed),
            row(6, "Write the release notes", .ready, model: "claude-opus-5-5", outcome: .succeeded, unread: true),
            row(7, "Audit the notification paths", .working, model: "claude-opus-5-5", quiet: 400),
        ]
    }

    static func helperRow(parentID: UUID) -> AgentInboxRow {
        let ended = now.addingTimeInterval(-60)
        return AgentInboxRow(id: id(8), title: "Trace the session handoff", projectName: "Array", state: .ready,
                             model: "openai-codex/gpt-5.5", lastActiveAt: ended, depth: 1, createdAt: ended,
                             parentId: parentID,
                             terminalEvent: AgentTerminalEvent(sequence: 1, turnID: "t", outcome: .succeeded, endedAt: ended),
                             hasTile: false)
    }

    static func haloFrame(in cell: AgentInbox96CellView, label: String) throws -> NSRect {
        let plate = cell.leadPlateForQA
        try expect(cell.leadPlateShownForQA && plate.spriteForQA.contents != nil,
                   "\(label): the leading Halo shows its character")
        let frame = plate.convert(plate.bounds, to: cell)
        try expect(frame.size == NSSize(width: 26, height: 26) && cell.bounds.contains(frame),
                   "\(label): the 26 pt Halo fits its row (\(frame))")
        for neighbour in cell.characterNeighboursForQA where neighbour.frame.intersects(frame) {
            throw Failure(description: "\(label): the Halo covers the \(neighbour.name)")
        }
        return frame
    }

    static func run() throws -> String {
        try expect(InboxLeadIconVariant.current == .halo, "run with the default Halo lead icon")
        let suite = "ArraySidebarCharacterChecks-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = AgentCharacterController.shared
        controller.reduceMotion = { false }
        var windowsVisible = true
        controller.windowIsVisible = { _ in windowsVisible }
        defaults.set(true, forKey: AgentCharacterConfig.enabledKey)
        controller.adopt(defaults: defaults)
        var windows: [NSWindow] = []
        defer { windows.forEach { $0.orderOut(nil) } }
        let out = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("qa-runs/agent-characters", isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var placed = 0

        func makeInbox(_ rows: [AgentInboxRow], height: CGFloat, appearance: NSAppearance.Name) -> AgentInboxView {
            let inbox = AgentInboxView(frame: NSRect(x: 0, y: 0, width: 300, height: height))
            inbox.clock = { now }
            inbox.prefersReducedMotion = { false }
            inbox.onRowAction = { _, _ in }
            inbox.wiredRowActions = [.settle, .snooze]
            let window = NSWindow(contentRect: inbox.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearance)
            window.contentView = inbox
            window.orderFrontOffscreenForChecks()
            windows.append(window)
            inbox.reload(rows: rows)
            inbox.layoutForQA()
            return inbox
        }

        // 1. Geometry, clearance, motion and the right character, in both appearances.
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let rows = stillsRows()
            let helper = helperRow(parentID: rows[0].id)
            let inbox = makeInbox(rows + [helper], height: 760, appearance: appearance)
            let tone: AgentCharacterAtlas.Appearance = appearance == .darkAqua ? .dark : .light
            for row in rows {
                guard let cell = inbox.cellForQA(id: row.id) else { throw Failure(description: "no card for \(row.title)") }
                cell.layoutSubtreeIfNeeded()
                guard let mark = cell.providerMarkRectForQA else {
                    throw Failure(description: "\(appearance.rawValue) '\(row.title)': no provider mark")
                }
                let halo = try haloFrame(in: cell, label: row.title)
                try expect(halo.maxX < mark.minX && cell.bounds.contains(mark),
                           "'\(row.title)': the provider mark has its own right slot (\(mark))")
                let layer = cell.leadPlateForQA.spriteForQA
                let expected = controller.atlas(for: row.id, appearance: tone)
                try expect((layer.contents as AnyObject?) === expected?.image,
                           "'\(row.title)': shows its own agent's character in the \(tone) atlas")
                let moving = row.state == .working || row.state == .approval
                try expect(layer.isAnimating == moving, "'\(row.title)' \(row.state): animating \(layer.isAnimating), wanted \(moving)")
                placed += 1
            }
            // The quiet one dozes.
            let quiet = inbox.cellForQA(id: id(7))?.leadPlateForQA.spriteForQA.plan
            try expect(quiet?.segments == [.repeating(.asleep)], "a working agent quiet 400 s is asleep")
            // Hover actions take the mark's right slot. The left Halo remains.
            guard inbox.hoverRowForQA(id: id(6)), let hovered = inbox.cellForQA(id: id(6)) else {
                throw Failure(description: "could not hover")
            }
            inbox.layoutForQA()
            try expect(hovered.hoverActionsShownForQA && hovered.providerMarkOpacityForQA == 0,
                       "under hover the provider mark fades")
            _ = try haloFrame(in: hovered, label: "hovered row")
            _ = inbox.hoverRowForQA(id: nil)
            inbox.layoutForQA()
            try expect(hovered.providerMarkOpacityForQA == 1, "the mark returns when the pointer leaves")
            guard let leadCell = inbox.cellForQA(id: rows[0].id), let leadMark = leadCell.providerMarkRectForQA,
                  let helperCell = inbox.cellForQA(id: helper.id), let helperMark = helperCell.providerMarkRectForQA,
                  let helperSprite = helperCell.characterRectForQA else {
                throw Failure(description: "\(appearance.rawValue): missing helper character or provider mark")
            }
            try expect(helperSprite.size == NSSize(width: 23, height: 14)
                       && helperCell.bounds.contains(helperSprite) && helperSprite.maxX < helperMark.minX,
                       "\(appearance.rawValue): the helper sprite fits its left column (\(helperSprite))")
            try expect(helperCell.characterNeighboursForQA.allSatisfy { !$0.frame.intersects(helperSprite) },
                       "\(appearance.rawValue): the helper sprite clears the labels")
            try expect((helperCell.characterLayerForQA.contents as AnyObject?)
                       === controller.atlas(for: helper.id, appearance: tone)?.image,
                       "\(appearance.rawValue): the helper shows its own character")
            try expect(abs(helperCell.convert(helperMark, to: inbox).maxX - leadCell.convert(leadMark, to: inbox).maxX) <= 0.5,
                       "\(appearance.rawValue): the helper provider mark aligns with the lead's right edge")
            try expect(helperCell.qaProviderMarkColourForQA == leadCell.qaProviderMarkColourForQA,
                       "\(appearance.rawValue): the helper uses the lead's provider mark colour")
            try capture(inbox.window!, to: out.appendingPathComponent("sidebar-\(tone.rawValue).png"))
        }

        // 2. Sixty rows in a short list: recycle every cell twice, scrolling.
        let many = (0..<60).map { n -> AgentInboxRow in
            let state: InboxState = [.working, .ready, .approval, .failed][n % 4]
            return AgentInboxRow(
                id: id(100 + n), title: "Agent \(n)", projectName: "Array", directoryName: "Array", state: state,
                model: ["claude-opus-5-5", "gpt-5.5"][n % 2], createdAt: now.addingTimeInterval(-Double(n)),
                terminalEvent: state == .ready ? AgentTerminalEvent(sequence: 1, turnID: "t", outcome: .succeeded,
                                                                    endedAt: now.addingTimeInterval(-900)) : nil,
                characterActivity: AgentCharacterActivity(action: .read, lastOutputAt: now))
        }
        let byID = Dictionary(uniqueKeysWithValues: many.map { ($0.id, $0) })
        func sweep(_ inbox: AgentInboxView, verify: Bool) throws -> Int {
            let clip = inbox.scrollViewForQA.contentView
            let documentHeight = inbox.scrollViewForQA.documentView?.frame.height ?? 0
            let before = AgentInbox96CellView.qaLayoutPassCount
            var y: CGFloat = 0
            for pass in 0..<2 {
                while y < documentHeight {
                    clip.scroll(to: NSPoint(x: 0, y: y))
                    inbox.scrollViewForQA.reflectScrolledClipView(clip)
                    inbox.layoutForQA()
                    if verify {
                        for cell in inbox.visibleCharacterCellsForQA {
                            guard let row = cell.rowForQA, let want = byID[row.id] else { continue }
                            let sprite = cell.leadPlateForQA.spriteForQA
                            try expect(cell.leadPlateShownForQA && (sprite.contents as AnyObject?)
                                       === controller.atlas(for: want.id, appearance: .dark)?.image,
                                       "a recycled card shows its own agent's character (\(want.title))")
                            try expect(sprite.isAnimating == (want.state == .working || want.state == .approval),
                                       "a recycled card animates only for a moving agent (\(want.title), pass \(pass))")
                        }
                    }
                    y += 37
                }
                y = 0
            }
            return AgentInbox96CellView.qaLayoutPassCount - before
        }
        let installsBefore = CharacterSpriteLayer.installCount
        let onInbox = makeInbox(many, height: 360, appearance: .darkAqua)
        let layoutsOn = try sweep(onInbox, verify: true)
        let installsOn = CharacterSpriteLayer.installCount - installsBefore

        // 3. Occlusion holds every visible character still; visibility restores them.
        onInbox.scrollViewForQA.contentView.scroll(to: .zero)
        onInbox.scrollViewForQA.reflectScrolledClipView(onInbox.scrollViewForQA.contentView)
        // The layout's head (the Ledger's For you list) can sit above the first
        // card; bring the first agent card into view.
        if let firstAgent = onInbox.itemsForQA.firstIndex(where: { $0.agentRow != nil }) {
            onInbox.scrollItemToVisibleForQA(firstAgent)
        }
        onInbox.layoutForQA()
        try expect(onInbox.visibleCharacterCellsForQA.contains { $0.leadPlateForQA.spriteForQA.isAnimating },
                   "the top of the list has moving characters before the window is covered")
        windowsVisible = false
        NotificationCenter.default.post(name: AgentCharacterController.visibilityDidChangeNotification, object: nil)
        try expect(onInbox.visibleCharacterCellsForQA.allSatisfy { !$0.leadPlateForQA.spriteForQA.isAnimating },
                   "an occluded window's characters hold still")
        windowsVisible = true
        NotificationCenter.default.post(name: AgentCharacterController.visibilityDidChangeNotification, object: nil)
        try expect(onInbox.visibleCharacterCellsForQA.contains { $0.leadPlateForQA.spriteForQA.isAnimating },
                   "visible again, the working ones move")

        // 4. Off: no sprite anywhere, and the same scroll lays out exactly as often.
        defaults.set(false, forKey: AgentCharacterConfig.enabledKey)
        controller.reload()
        func noSprite(_ cell: AgentInbox96CellView) -> Bool {
            !cell.leadPlateShownForQA && cell.leadPlateForQA.spriteForQA.contents == nil
                && !cell.leadPlateForQA.spriteForQA.isAnimating
                && cell.characterRectForQA == nil && cell.characterLayerForQA.contents == nil
                && !cell.characterLayerForQA.isAnimating
        }
        try expect(onInbox.visibleCharacterCellsForQA.allSatisfy { noSprite($0) },
                   "off in Settings leaves no sprite on screen")
        let offInbox = makeInbox(many, height: 360, appearance: .darkAqua)
        let layoutsOff = try sweep(offInbox, verify: false)
        try expect(offInbox.visibleCharacterCellsForQA.allSatisfy { noSprite($0) },
                   "a list built while off makes no sprite")
        try expect(layoutsOn == layoutsOff,
                   "scrolling 60 rows: \(layoutsOn) card layouts with characters vs \(layoutsOff) without")
        return "Sidebar character checks passed: \(placed) Halo cards in Aqua + Dark Aqua, left-column helper with aligned provider mark, mark hover fade, 60 rows recycled twice (\(installsOn) installs), \(layoutsOn) = \(layoutsOff) scroll layouts on vs off, occlusion pause, off leaves none"
    }

    static func capture(_ window: NSWindow, to url: URL) throws {
        CATransaction.flush()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber),
                                                  [.boundsIgnoreFraming, .bestResolution]),
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw Failure(description: "capture failed")
        }
        try data.write(to: url)
    }
}
