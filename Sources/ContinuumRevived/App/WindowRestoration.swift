import AppKit
import ContinuumRevivedCore

/// Array restores its own canvas from `<project>/.array/`, so it never asks
/// macOS to restore windows. Left on, an unclean exit makes AppKit present a
/// "reopen windows?" alert before `applicationDidFinishLaunching` runs, and the
/// launch waits behind it until someone answers. With that off, Array keeps the
/// workspace window's frame and full-screen state itself, in the defaults domain,
/// where an unclean exit cannot lose them. Settings is an overlay inside that
/// window, so it has no frame of its own.
@MainActor
enum WindowRestoration {
    /// `CONTINUUM_LEGACY_WINDOW_RESTORATION=1` restores the old behaviour for the RED arm.
    private static var legacy: Bool { ProcessInfo.processInfo.environment["CONTINUUM_LEGACY_WINDOW_RESTORATION"] == "1" }

    /// AppKit reads this before it looks for saved window state; registering it
    /// means a crash history can never put the alert up, whatever state an older
    /// version left behind.
    static func registerDefaults() {
        if legacy { return }
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
    }

    /// No window records state, so AppKit saves nothing for the next launch.
    static func optOut(_ window: NSWindow) {
        if legacy { return }
        window.isRestorable = false
    }

    private static let workspaceName = "ArrayWorkspaceWindow"
    /// Names the saved placement a check works on.
    static let checkPlacementKey = "CONTINUUM_WINDOW_PLACEMENT_QA"

    /// Where this process keeps the workspace window's placement, or nil when it
    /// must not: a check, a traced launch or a driven preview puts the window
    /// where no user left it.
    static var placementName: String? {
        // RED arm of the witness: nothing is kept.
        if ProcessInfo.processInfo.environment["CONTINUUM_LEGACY_WINDOW_PLACEMENT"] == "1" { return nil }
        if CommandLine.arguments.contains(where: { $0.hasPrefix("--") && $0.hasSuffix("-check") }) {
            return ProcessInfo.processInfo.environment[checkPlacementKey]
        }
        if LaunchTimeline.tracePath != nil || MultiplayerPreview.current?.driver != nil { return nil }
        return workspaceName
    }

    private static func fullScreenKey(_ name: String) -> String { "\(name).fullScreen" }

    /// Puts the window where it was left, and keeps saving it from then on.
    static func restorePlacement(of window: NSWindow) {
        guard let name = placementName else { return }
        window.setFrameAutosaveName(name)
    }

    /// The saved frame is the one outside full screen, so nothing is saved
    /// between entering and leaving it.
    static func willEnterFullScreen(_ window: NSWindow) {
        guard let name = placementName, window.frameAutosaveName == name else { return }
        window.saveFrame(usingName: name)
        window.setFrameAutosaveName("")
    }

    static func didChangeFullScreen(_ window: NSWindow, isFullScreen: Bool) {
        guard let name = placementName else { return }
        UserDefaults.standard.set(isFullScreen, forKey: fullScreenKey(name))
        if !isFullScreen { window.setFrameAutosaveName(name) }
    }

    /// Once the window is on screen: back into full screen if it was left there.
    static func reenterFullScreen(_ window: NSWindow, toggle: (NSWindow) -> Void = { $0.toggleFullScreen(nil) }) {
        guard let name = placementName, UserDefaults.standard.bool(forKey: fullScreenKey(name)) else { return }
        toggle(window)
    }

    static func forgetPlacement(named name: String) {
        NSWindow.removeFrame(usingName: name)
        UserDefaults.standard.removeObject(forKey: fullScreenKey(name))
    }
}



/// `--window-restoration-check`: the window launch builds asks macOS to restore
/// nothing, and Array brings its frame and full-screen state back itself. Each
/// "launch" is a separate process using the production window builder and
/// delegate methods; one quits normally and one is killed. A real full-screen
/// transition is not driven: the check calls the delegate methods AppKit calls
/// and records whether a relaunch asks to enter full screen again.
@MainActor
enum WindowRestorationChecks {
    struct Failure: Error { let message: String }
    private static let phaseArgument = "--window-placement-phase"
    private static let moved = NSRect(x: 140, y: 160, width: 1040, height: 700)

    static func run() throws {
        if let index = CommandLine.arguments.firstIndex(of: phaseArgument), CommandLine.arguments.indices.contains(index + 1) {
            try runPhase(CommandLine.arguments[index + 1])
            return
        }
        let name = "ArrayWindowPlacementCheck-\(UUID().uuidString)"
        var failures: [String] = []
        /// One launch: what it found, and then what it did before it ended.
        func launch(_ phase: String, killed: Bool = false) throws -> String {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
            process.arguments = ["--window-restoration-check", phaseArgument, phase]
            process.environment = ProcessInfo.processInfo.environment.merging([WindowRestoration.checkPlacementKey: name]) { $1 }
            process.standardOutput = pipe
            try process.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            let ended = killed ? process.terminationReason == .uncaughtSignal : process.terminationStatus == 0
            guard ended, let line = output.split(separator: "\n").last(where: { $0.hasPrefix("PLACEMENT ") }) else {
                throw Failure(message: "the \(phase) launch did not finish (status \(process.terminationStatus))")
            }
            return String(line.dropFirst("PLACEMENT ".count))
        }
        func expect(_ found: String, _ frame: NSRect, fullScreen: Bool, _ label: String) {
            let wanted = "\(NSStringFromRect(frame)) reenter=\(fullScreen)"
            print("METRIC window placement \(label): found \(found)")
            if found != wanted { failures.append("\(label): expected \(wanted), found \(found)") }
        }
        defer {
            WindowRestoration.forgetPlacement(named: name)
            UserDefaults.standard.synchronize()
        }
        _ = try launch("move")
        expect(try launch("report"), moved, fullScreen: false, "after a quit")
        _ = try launch("enter-full-screen-and-die", killed: true)
        expect(try launch("report"), moved, fullScreen: true, "after being killed in full screen")
        _ = try launch("leave-full-screen")
        expect(try launch("report"), moved, fullScreen: false, "after leaving full screen")
        let moveAgain = moved.offsetBy(dx: 60, dy: -40)
        _ = try launch("move-and-die", killed: true)
        expect(try launch("report"), moveAgain, fullScreen: false, "after being killed once moved")
        guard failures.isEmpty else { throw Failure(message: failures.joined(separator: "; ")) }
        print("MATRIX-NOTE: --window-restoration-check passed: the workspace window is not restorable by macOS, and its frame and full-screen state came back in a new process after a quit and after being killed.")
    }

    private static func runPhase(_ phase: String) throws {
        let canvas = CanvasState(viewport: .init(x: 0, y: 0, zoom: 1), tiles: [], groups: [], lastActiveTileId: nil)
        let app = AppDelegate()
        let window = app.makeWorkspaceWindow(canvasView: CanvasNSView(canvasState: canvas), title: "Restoration check")
        app.adoptWindowForChecks(window)
        guard window.isRestorable == false else {
            throw Failure(message: "the workspace window launch builds still asks macOS to restore it")
        }
        guard UserDefaults.standard.bool(forKey: "ApplePersistenceIgnoreState") else {
            throw Failure(message: "ApplePersistenceIgnoreState is not set, so a crash history could raise the reopen-windows alert")
        }
        var reentered = false
        WindowRestoration.reenterFullScreen(window) { _ in reentered = true }
        print("PLACEMENT \(NSStringFromRect(window.frame)) reenter=\(reentered)")
        fflush(stdout)
        let note = Notification(name: NSWindow.didEnterFullScreenNotification, object: window)
        func die() {
            // The defaults daemon already holds the write; nothing else is flushed.
            UserDefaults.standard.synchronize()
            kill(getpid(), SIGKILL)
        }
        switch phase {
        case "move": window.setFrame(moved, display: false)
        case "move-and-die": window.setFrame(moved.offsetBy(dx: 60, dy: -40), display: false); die()
        case "enter-full-screen-and-die":
            app.windowWillEnterFullScreen(note)
            window.setFrame(NSRect(x: 0, y: 0, width: 1400, height: 880), display: false)
            app.windowDidEnterFullScreen(note)
            die()
        case "leave-full-screen":
            // As AppKit does: the window is back at its own frame before this arrives.
            app.windowWillEnterFullScreen(note)
            app.windowDidExitFullScreen(note)
        default: break
        }
        UserDefaults.standard.synchronize()
    }
}
