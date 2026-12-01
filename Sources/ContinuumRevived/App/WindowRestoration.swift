import AppKit
import ContinuumRevivedCore

/// Array restores its own canvas from `<project>/.array/`, so it never asks
/// macOS to restore windows. Left on, an unclean exit makes AppKit present a
/// "reopen windows?" alert before `applicationDidFinishLaunching` runs, and the
/// launch waits behind it until someone answers.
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

    /// No window records state, so nothing is saved for the next launch.
    static func optOut(_ window: NSWindow) {
        if legacy { return }
        window.isRestorable = false
    }
}

@MainActor
enum WindowRestorationChecks {
    struct Failure: Error { let message: String }

    static func run() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("window-restoration-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let canvas = CanvasState(viewport: .init(x: 0, y: 0, zoom: 1), tiles: [], groups: [], lastActiveTileId: nil)
        let app = AppDelegate()
        let window = app.makeWorkspaceWindow(canvasView: CanvasNSView(canvasState: canvas), title: "Restoration check")
        defer { window.close() }
        guard window.isRestorable == false else {
            throw Failure(message: "the workspace window launch builds still asks macOS to restore it")
        }
        guard UserDefaults.standard.bool(forKey: "ApplePersistenceIgnoreState") else {
            throw Failure(message: "ApplePersistenceIgnoreState is not set, so a crash history could raise the reopen-windows alert")
        }
        print("MATRIX-NOTE: --window-restoration-check passed: the production workspace window is not restorable and saved window state is ignored at launch.")
    }
}
