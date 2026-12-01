import AppKit
import ContinuumRevivedCore

/// `--terminal-tmux-config-gate-check`: no tmux server is started while its
/// config cannot be read, and the terminals waiting on it say why and can be
/// retried.
///
/// A new tmux server opens `~/.tmux.conf` before it answers anyone. When that
/// links into a protected folder and macOS has no decision yet, the open is held
/// until someone answers the prompt, so the server sits there and every command
/// behind it waits out its deadline. Here `HOME` is a temporary directory whose
/// `.tmux.conf` is a FIFO (an open that does not return until the check opens
/// the other end, standing in for the answer), and `tmux` is a stand-in that
/// starts a "server" the way tmux does: it reads the config first. No real tmux
/// runs.
@MainActor
enum TerminalTmuxConfigGateChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static func require(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure(description: label) }
        print("PASS tmux config gate: \(label)")
    }

    static func run() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("array-tmux-config-gate-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home"), projectRoot = root.appendingPathComponent("project")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        defer {
            // A server the gate should have stopped from starting is still held.
            let pkill = Process()
            pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            pkill.arguments = ["-9", "-f", root.path + "/"]
            try? pkill.run(); pkill.waitUntilExit()
            try? fm.removeItem(at: root)
        }
        let config = home.appendingPathComponent(".tmux.conf")
        guard mkfifo(config.path, 0o600) == 0 else { throw Failure(description: "could not make the held config") }
        setenv("HOME", home.path, 1)
        unsetenv("XDG_CONFIG_HOME")

        let log = root.appendingPathComponent("tmux.log")
        let tmux = root.appendingPathComponent("tmux")
        try """
        #!/bin/sh
        # An absolute directory: a terminal surface runs this with the real HOME.
        state='\(home.path)'
        echo "$@" >> '\(log.path)'
        case "$1" in
          new-session)
            if [ "$2" = "-t" ]; then head -n 1 >> "$state/typed-$3"; sleep 30; exit 0; fi
            case "$*" in *"$(cat "$state/slow" 2>/dev/null || echo no-slow-session)"*) sleep 3 ;; esac
            [ -e "$state/answered" ] || cat "$state/.tmux.conf" >/dev/null
            : > "$state/server"; echo %1 ;;
          new-window) [ -e "$state/server" ] || exit 1; echo %2 ;;
          has-session|list-panes) exit 1 ;;
        esac
        """.write(to: tmux, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmux.path)
        func serverStarts() -> Int {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
                .filter { $0.hasPrefix("new-session -d") }.count
        }

        let suite = "continuum.tmux-config-gate-check.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: TmuxPersistenceConfig.enabledKey)
        defaults.set(tmux.path, forKey: TmuxPersistenceConfig.pathKey)
        let project = Project(id: UUID(), name: "tmux-config-gate", rootPath: projectRoot.path, createdAt: Date(), updatedAt: Date(),
                              defaultLaunchProfileId: "shell", editorPreference: .auto,
                              settings: ProjectSettings(restorePolicy: .restoreDescriptors, browserStoragePolicy: .perProject,
                                                        terminalClosePolicy: .askWhenRunning))
        let tiles = (0..<3).map { index in
            Tile(id: UUID(), kind: .terminal, title: "Shell",
                 frame: TileFrame(x: Double(index) * 420, y: 0, width: 400, height: 300), zPosition: .fromLegacyRank(index),
                 runtimeRef: nil, metadata: TileMetadata(launchProfileId: "shell"))
        }
        let store = ProjectStore(projectRoot: projectRoot)
        try store.saveProject(project)
        try store.saveCanvas(CanvasState(viewport: CanvasViewport(x: 0, y: 0, zoom: 1), tiles: tiles, groups: [], lastActiveTileId: nil))
        let canvas = CanvasNSView(canvasState: try store.loadCanvas())
        canvas.setFrameSize(CGSize(width: 1300, height: 800))
        for tile in tiles { canvas.install(tileView: DescriptorTileNSView(tile: tile), for: tile) }
        let spawner = TileSpawner(canvasView: canvas, ghostty: try GhosttyRuntimeContext(), browserEngine: BrowserEngineContext(),
                                  projectStore: store, project: project, defaults: defaults,
                                  tmuxPathResolver: { _ in tmux.path })
        spawner.terminalSessionTargetProvider = { .project(projectId: project.id) }

        var outcomes: [UUID: [TileSpawner.RestartOutcome]] = [:]
        func pump(_ seconds: TimeInterval, until condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !condition(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            return condition()
        }
        func placeholder(_ tile: Tile) -> DescriptorTileNSView? { canvas.tileView(for: tile.id) as? DescriptorTileNSView }

        // Boot's restore, three terminals queued behind one another.
        let started = Date()
        for tile in tiles {
            spawner.restartTerminalTileDeferringTmux(tileId: tile.id, stillWanted: { true }) { outcomes[tile.id, default: []].append($0) }
        }
        let settled = pump(30) { outcomes.count == tiles.count }
        let waited = Date().timeIntervalSince(started)
        print(String(format: "METRIC tmux config gate held restores=%d settled=%d seconds=%.1f serverStarts=%d (informational)",
                     tiles.count, outcomes.count, waited, serverStarts()))
        try require(serverStarts() == 0, "no tmux server is started while its config cannot be read (\(serverStarts()) started)")
        try require(settled && waited < 5, String(format: "all three restores gave up in %.1f s", waited))
        for tile in tiles {
            guard let view = placeholder(tile) else { throw Failure(description: "a waiting terminal lost its placeholder") }
            try require(view.qaBodyText.contains("could not reconnect"), "the tile says it could not reconnect: \(view.qaBodyText)")
            try require(view.qaRestoreDetail?.contains("tmux config") == true, "it says what it is waiting for: \(view.qaRestoreDetail ?? "nothing")")
            try require(view.qaRetryButton != nil, "it offers a retry")
        }

        // CONTINUUM_TMUX_GATE_RENDER=<directory>: the waiting tile in both appearances.
        if let directory = ProcessInfo.processInfo.environment["CONTINUUM_TMUX_GATE_RENDER"], let view = placeholder(tiles[0]) {
            try render(view, into: URL(fileURLWithPath: directory))
        }

        // The prompt is answered: opening the other end lets the held open return.
        fm.createFile(atPath: home.appendingPathComponent("answered").path, contents: nil)
        let writer = open(config.path, O_WRONLY | O_NONBLOCK)
        try require(writer >= 0, "one open of the config was left waiting for the answer")
        close(writer)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        // The config stays a FIFO; from here a reader of it has a writer waiting.
        try fm.removeItem(at: config)
        fm.createFile(atPath: config.path, contents: Data("# answered\n".utf8))

        for tile in tiles { placeholder(tile)?.qaRetryButton?.performClick(nil) }
        let live = pump(15) { tiles.allSatisfy { canvas.tileView(for: $0.id) is TerminalTileNSView } }
        let runtimes = outcomes.values.flatMap { $0 }.compactMap { outcome -> GhosttyTerminalRuntime? in
            if case let .restarted(runtime) = outcome { return runtime }
            return nil
        }
        defer { runtimes.forEach { $0.terminate(policy: .force) } }
        try require(live && runtimes.count == tiles.count, "Retry brought all three terminals back (\(runtimes.count) restarted)")
        try require(serverStarts() >= 1, "the server was started once the config could be read")

        try sessionsDoNotWaitOnEachOther(root: root, home: home, defaults: defaults, tmux: tmux.path)
    }

    private static func render(_ view: NSView, into directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let window = NSWindow(contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            let home = view.superview, frame = view.frame
            window.contentView?.addSubview(view)
            view.frame = view.bounds
            window.orderFrontOffscreenForChecks()
            view.viewDidChangeEffectiveAppearance()
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                throw Failure(description: "could not render the waiting tile")
            }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                throw Failure(description: "could not encode the waiting tile")
            }
            try png.write(to: directory.appendingPathComponent("tmux-retry-\(name).png"))
            home?.addSubview(view)
            view.frame = frame
            window.close()
        }
    }

    /// Two projects, so two tmux sessions, one of them slow. The other's
    /// terminal comes live meanwhile, and keys typed into its placeholder reach
    /// it.
    private static func sessionsDoNotWaitOnEachOther(root: URL, home: URL, defaults: UserDefaults, tmux: String) throws {
        try? FileManager.default.removeItem(at: home.appendingPathComponent("server"))
        let ghostty = try GhosttyRuntimeContext()
        func scene(_ name: String) throws -> (project: Project, tile: Tile, canvas: CanvasNSView, spawner: TileSpawner, window: NSWindow) {
            let projectRoot = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
            let project = Project(id: UUID(), name: name, rootPath: projectRoot.path, createdAt: Date(), updatedAt: Date(),
                                  defaultLaunchProfileId: "shell", editorPreference: .auto,
                                  settings: ProjectSettings(restorePolicy: .restoreDescriptors, browserStoragePolicy: .perProject,
                                                            terminalClosePolicy: .askWhenRunning))
            let tile = Tile(id: UUID(), kind: .terminal, title: "Shell",
                            frame: TileFrame(x: 0, y: 0, width: 600, height: 400), zPosition: .fromLegacyRank(0),
                            runtimeRef: nil, metadata: TileMetadata(launchProfileId: "shell"))
            let store = ProjectStore(projectRoot: projectRoot)
            try store.saveProject(project)
            try store.saveCanvas(CanvasState(viewport: CanvasViewport(x: 0, y: 0, zoom: 1), tiles: [tile], groups: [], lastActiveTileId: nil))
            let canvas = CanvasNSView(canvasState: try store.loadCanvas())
            canvas.setFrameSize(CGSize(width: 900, height: 600))
            let window = NSWindow(contentRect: canvas.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = canvas
            window.orderFrontOffscreenForChecks()
            canvas.install(tileView: DescriptorTileNSView(tile: tile), for: tile)
            let spawner = TileSpawner(canvasView: canvas, ghostty: ghostty, browserEngine: BrowserEngineContext(),
                                      projectStore: store, project: project, defaults: defaults,
                                      tmuxPathResolver: { _ in tmux })
            spawner.terminalSessionTargetProvider = { .project(projectId: project.id) }
            return (project, tile, canvas, spawner, window)
        }
        let slow = try scene("slow"), quick = try scene("quick")
        defer { slow.window.close(); quick.window.close() }
        try Data(TmuxSession.projectSessionName(projectId: slow.project.id).utf8).write(to: home.appendingPathComponent("slow"))
        ProcessTmuxControl.forgetUnansweredCommands()

        var finished: [String] = []
        var runtimes: [GhosttyTerminalRuntime] = []
        defer { runtimes.forEach { $0.terminate(policy: .force) } }
        for (name, scene) in [("slow", slow), ("quick", quick)] {
            scene.spawner.restartTerminalTileDeferringTmux(tileId: scene.tile.id, stillWanted: { true }) { outcome in
                finished.append(name)
                if case let .restarted(runtime) = outcome { runtimes.append(runtime) }
            }
        }
        guard let waiting = quick.canvas.tileView(for: quick.tile.id) as? DescriptorTileNSView else {
            throw Failure(description: "the quick terminal has no placeholder")
        }
        _ = waiting.acquireFocus(reason: .userClick)
        try require(quick.window.firstResponder === waiting, "a reconnecting terminal holds the keyboard")
        for (character, code) in [("o", 31), ("k", 40), ("\r", 36)] {
            guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: quick.window.windowNumber, context: nil, characters: character,
                                             charactersIgnoringModifiers: character, isARepeat: false, keyCode: UInt16(code))
            else { throw Failure(description: "could not make a key event") }
            quick.window.sendEvent(key)
        }
        let deadline = Date().addingTimeInterval(15)
        while finished.count < 2, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        print("METRIC tmux restore chains finished=\(finished.joined(separator: ",")) restarted=\(runtimes.count) (informational)")
        try require(finished == ["quick", "slow"] && runtimes.count == 2, "another session's terminal did not wait behind the slow one: \(finished)")
        let typed = home.appendingPathComponent("typed-\(TmuxSession.projectSessionName(projectId: quick.project.id))")
        func received() -> String { (try? String(contentsOf: typed, encoding: .utf8)) ?? "" }
        let typedBy = Date().addingTimeInterval(10)
        while !received().contains("ok"), Date() < typedBy { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        try require(received().contains("ok"), "what was typed while reconnecting reached the terminal: '\(received())'")
    }
}
