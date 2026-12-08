import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// The composer growing a line at a time in a real agent tile with a transcript
/// above it, offscreen. `check()` runs inside `--composer-popover-motion-check`;
/// `film(to:)` inside `--choice-feel-film-check`.
@MainActor
enum ComposerGrowthProbe {
    struct Failure: Error, CustomStringConvertible { let description: String }

    @MainActor
    private struct Fixture {
        let window: NSWindow
        let composer: AgentComposerView
        let transcript: AgentTranscriptCanvasView
        let tileView: ManagedAgentTileNSView

        init(appearance: NSAppearance? = nil) throws {
            let tile = Tile(
                id: UUID(), kind: .managedAgent, title: "Implementation review",
                frame: TileFrame(x: 10, y: 10, width: 520, height: 420),
                zPosition: .fromLegacyRank(1), runtimeRef: nil,
                metadata: TileMetadata(launchProfileId: "managed-agent"))
            let canvas = CanvasNSView(canvasState: CanvasState(
                viewport: CanvasViewport(x: 0, y: 0, zoom: 1), tiles: [tile], groups: [], lastActiveTileId: nil))
            canvas.frame = NSRect(x: 0, y: 0, width: 540, height: 440)
            window = NSWindow(contentRect: canvas.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = appearance
            window.contentView = canvas
            window.orderFrontOffscreenForChecks()
            let thread = "composer-growth"
            let view = ManagedAgentTileNSView(tile: tile, threadId: thread)
            canvas.install(tileView: view, for: tile)
            view.wakeChrome()
            view.qaInstallTranscriptSnapshotForChecks(ManagedAgentTranscriptModel(
                qaRestoring: LabFixtures.transcriptReviewDocument(.turnBoundary), threadId: thread))
            canvas.layoutSubtreeIfNeeded()
            guard let composer = view.qaComposerForChecks, let transcript = view.qaCanvasTranscript else {
                throw Failure(description: "composer growth: the tile has no composer or drawn transcript")
            }
            self.composer = composer
            self.transcript = transcript
            tileView = view
            transcript.flushPendingVisualUpdate()
            window.makeFirstResponder(composer.textView)
            composer.qaTypeForChecks("First line of the prompt")
        }

        func close() { window.orderOut(nil); window.close() }

        /// Composer height, and the gap between the transcript's foot and the
        /// composer's head: constant when the two move as one.
        var sample: (height: CGFloat, gap: CGFloat) {
            let box = composer.convert(composer.bounds, to: nil)
            let above = transcript.convert(transcript.bounds, to: nil)
            return (box.height, above.minY - box.maxY)
        }
    }

    static func check() async throws {
        func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
            if !condition { throw Failure(description: "composer growth: \(message())") }
        }
        let previous = ComposerPopoverMotion.reduceMotionOverride
        ComposerPopoverMotion.reduceMotionOverride = false
        defer { ComposerPopoverMotion.reduceMotionOverride = previous }
        let fixture = try Fixture()
        defer { fixture.close() }
        let composer = fixture.composer
        try await Task.sleep(for: .milliseconds(250))
        let rest = fixture.sample
        try expect(composer.qaResizeLag == 0, "the first line never settled")

        func run(_ what: String, _ edit: () -> Void) async throws -> [(height: CGFloat, gap: CGFloat)] {
            edit()
            let measured = composer.qaMeasurementCount
            var samples: [(height: CGFloat, gap: CGFloat)] = []
            var easing = 0
            let end = ContinuousClock.now + .milliseconds(300)
            while ContinuousClock.now < end {
                fixture.window.layoutIfNeeded()
                samples.append(fixture.sample)
                if composer.qaResizeLag != 0 {
                    easing += 1
                    try expect(composer.qaMeasurementCount == measured, "\(what): a step of the ease measured the text")
                }
                try await Task.sleep(for: .milliseconds(4))
            }
            try expect(ComposerPopoverMotion.reducesMotion ? easing == 0 : easing > 2, "\(what): \(easing) samples caught the ease")
            let drift = samples.map { abs($0.gap - rest.gap) }.max() ?? 0
            try expect(drift <= 1, "\(what): the transcript came \(drift)pt out of register with the composer")
            return samples
        }

        let line = composer.qaHeightMeasurement?.lineHeight ?? 0
        let grown = try await run("adding a line") { composer.qaTypeForChecks("\nSecond") }
        let heights = grown.map(\.height)
        try expect(zip(heights, heights.dropFirst()).allSatisfy { $0 <= $1 }, "growth was not monotonic: \(heights)")
        try expect(heights.contains { $0 > rest.height + 1 && $0 < rest.height + line - 1 }, "no in-between height: \(heights)")
        try expect(abs(heights.last! - rest.height - line) <= 1, "growth ended at \(heights.last!), not one line above \(rest.height)")

        // Two more lines before the first has landed: one continuous move.
        let twice = try await run("two fast lines") {
            composer.qaTypeForChecks("\nThird")
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            composer.qaTypeForChecks("\nFourth")
        }.map(\.height)
        try expect(zip(twice, twice.dropFirst()).allSatisfy { $0 <= $1 }, "a second line mid-ease jumped back: \(twice)")
        try expect(abs(twice.last! - rest.height - line * 3) <= 1, "four lines ended at \(twice.last!)")

        let shrunk = try await run("removing the lines") {
            composer.textView.insertText("One", replacementRange: NSRange(location: 0, length: (composer.textView.string as NSString).length))
        }.map(\.height)
        try expect(zip(shrunk, shrunk.dropFirst()).allSatisfy { $0 >= $1 } && abs(shrunk.last! - rest.height) <= 1,
                   "shrinking did not ease back to one line: \(shrunk)")

        ComposerPopoverMotion.reduceMotionOverride = true
        let calm = try await run("Reduce Motion") { composer.qaTypeForChecks("\nTwo") }.map(\.height)
        try expect(Set(calm).count == 1 && abs(calm[0] - rest.height - line) <= 1, "Reduce Motion eased: \(calm)")
        ComposerPopoverMotion.reduceMotionOverride = false
        try await checkSend()
        print("Composer growth passed: \(Set(heights).count) heights per line, seam held, no measuring in the ease, instant under Reduce Motion")
    }

    /// Send from four lines: the box eases back to one while the prompt lands in
    /// the transcript, whose last line stays on the composer's edge every frame.
    private static func checkSend() async throws {
        func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
            if !condition { throw Failure(description: "composer send: \(message())") }
        }
        let fixture = try Fixture()
        defer { fixture.close() }
        let composer = fixture.composer, transcript = fixture.transcript
        let sent = "Ship the composer ease"
        // What the app does with an accepted prompt: echo it, then clear the draft.
        fixture.tileView.onSubmitPrompt = { prompt in
            fixture.tileView.qaBeginOptimisticSubmissionForChecks(prompt)
            composer.acceptCurrentSendIntent()
        }
        composer.qaTypeForChecks("\nSecond\nThird\n" + sent)
        try await Task.sleep(for: .milliseconds(300))
        fixture.window.layoutIfNeeded()
        let rest = fixture.sample
        let contentBefore = transcript.qaMaximumScrollOffset
        try expect(transcript.qaMaximumScrollOffset - transcript.qaScrollOffset <= 1, "fixture: the transcript is not at its end")

        composer.composerRequestedSend(composer.textView)
        try expect(composer.textView.string.isEmpty, "Send did not clear the draft")
        var easing = 0
        var worst: (pin: CGFloat, seam: CGFloat) = (0, 0)
        let end = ContinuousClock.now + .milliseconds(400)
        while ContinuousClock.now < end {
            fixture.window.layoutIfNeeded()
            if composer.qaResizeLag != 0 { easing += 1 }
            worst.pin = max(worst.pin, transcript.qaMaximumScrollOffset - transcript.qaScrollOffset)
            worst.seam = max(worst.seam, abs(fixture.sample.gap - rest.gap))
            try await Task.sleep(for: .milliseconds(4))
        }
        try expect(easing > 2, "the collapse did not ease (\(easing) samples)")
        try expect(worst.pin <= 1, "the transcript came \(worst.pin)pt off its end during the collapse")
        try expect(worst.seam <= 1, "the transcript came \(worst.seam)pt out of register with the composer")
        try expect(transcript.qaMaximumScrollOffset > contentBefore, "the sent prompt never landed in the transcript")
        try expect(fixture.sample.height < rest.height, "the composer did not collapse")
    }

    /// One strip per added line, 1 → 4: before, each height the ease shows, settled.
    static func film(to directory: URL, appearance: NSAppearance) async throws {
        let animations = ComposerPopoverMotion.animationsEnabledInChecks
        let reduced = ComposerPopoverMotion.reduceMotionOverride
        ComposerPopoverMotion.animationsEnabledInChecks = true
        ComposerPopoverMotion.reduceMotionOverride = false
        defer {
            ComposerPopoverMotion.animationsEnabledInChecks = animations
            ComposerPopoverMotion.reduceMotionOverride = reduced
        }
        let fixture = try Fixture(appearance: appearance)
        defer { fixture.close() }
        try await Task.sleep(for: .milliseconds(300))
        for (index, text) in ["\nSecond line", "\nThird line", "\nFourth line"].enumerated() {
            var frames = [try ChoiceFeelStills.image(of: fixture.window, panel: nil)]
            var last = fixture.sample.height
            var stamps = ["before"]
            let start = CACurrentMediaTime()
            func shoot() throws {
                last = fixture.sample.height
                stamps.append("\(Int((CACurrentMediaTime() - start) * 1000))")
                frames.append(try ChoiceFeelStills.image(of: fixture.window, panel: nil))
            }
            fixture.composer.qaTypeForChecks(text)
            // A frame per height the ease shows: on a busy Mac fixed times repeat one.
            while CACurrentMediaTime() - start < 0.4 {
                try await Task.sleep(for: .milliseconds(2))
                fixture.window.layoutIfNeeded()
                if fixture.sample.height != last { try shoot() }
            }
            try shoot()
            let strip = try ChoiceFeelStills.hstack(frames)
            guard let png = NSBitmapImageRep(cgImage: strip).representation(using: .png, properties: [:]) else {
                throw Failure(description: "composer growth: could not encode the strip")
            }
            try png.write(to: directory.appendingPathComponent(
                "composer-grow-\(index + 1)-to-\(index + 2)-" + stamps.joined(separator: "-") + ".png"))
        }
    }
}
