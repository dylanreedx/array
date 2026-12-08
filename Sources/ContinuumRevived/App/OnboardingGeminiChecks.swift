import AppKit
import ContinuumRevivedCore

extension OnboardingPanel {
    /// The Gemini sign-in row, from the production probes in the real panel,
    /// against a fake agy: sign-in guidance only for agy's own signed-out
    /// answer. Each case is read off the row's labels, checked for fit, and
    /// rendered in light and dark. Part of `--onboarding-panel-check`.
    static func runGeminiAuthRowSelfCheck() throws {
        let fm = FileManager.default
        let bin = fm.temporaryDirectory.appendingPathComponent("array-onboarding-agy-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: bin) }
        let agy = bin.appendingPathComponent("agy")
        let artifacts = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("qa-runs/onboarding-gemini-row", isDirectory: true)
        try fm.createDirectory(at: artifacts, withIntermediateDirectories: true)

        let probes = liveProbes(environment: { ["PATH": bin.path] }).filter { ["gemini", "gemini-auth"].contains($0.id) }
        let panel = OnboardingPanel(probes: probes)
        panel.show(near: nil)
        defer { panel.close() }
        var red: [String] = []
        func row(_ name: String, agyBody: String?, _ accepts: (_ status: String, _ guidance: String) -> Bool) throws {
            try? fm.removeItem(at: agy)
            if let agyBody {
                try "#!/bin/sh\n[ \"$1\" = models ] || exit 2\n\(agyBody)\n".write(to: agy, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)
            }
            panel.recheckForQA()
            let status = panel.statusTextForQA("gemini-auth") ?? "", guidance = panel.guidanceTextForQA("gemini-auth") ?? ""
            var ok = accepts(status, guidance)
            guard let content = panel.contentViewForQA, let window = content.window else {
                throw SelfCheckError.message("no onboarding content to render")
            }
            content.layoutSubtreeIfNeeded()
            let width = (guidance as NSString).size(
                withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)]).width
            if width > content.bounds.width - 36 { ok = false }
            for (label, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                window.appearance = NSAppearance(named: appearance)
                content.layoutSubtreeIfNeeded()
                guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
                    throw SelfCheckError.message("could not render the Gemini row")
                }
                content.cacheDisplay(in: content.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?
                    .write(to: artifacts.appendingPathComponent("\(name)-\(label).png"))
            }
            print("WITNESS onboarding \(name): \(ok ? "PASS" : "FAIL") — \(status) \(guidance) (\(Int(width))pt)")
            if !ok { red.append(name) }
        }
        func asksForSignIn(_ text: String) -> Bool { text.hasPrefix("Sign in:") }
        func unsure(_ status: String, _ text: String) -> Bool {
            status == "✗" && !asksForSignIn(text) && text.contains("Couldn't check agy")
                && text.contains("offline") && text.contains("signed out")
        }
        try row("signed-out", agyBody: "echo 'Error: Please sign in to view available models.' >&2; exit 1") { $0 == "✗" && asksForSignIn($1) }
        try row("offline", agyBody: "echo 'Error: dial tcp: network is unreachable' >&2; exit 1", unsure)
        try row("crashed", agyBody: "kill -9 $$", unsure)
        try row("no-gemini-models", agyBody: "printf 'claude-opus-5-5-high\\tClaude\\n'") {
            $0 == "✗" && !asksForSignIn($1) && $1.contains("no Gemini models")
        }
        try row("not-installed", agyBody: nil) { $0 == "✗" && !asksForSignIn($1) && $1.contains("Install agy") }
        try row("signed-in", agyBody: "printf 'gemini-4-hydrogen-low\\tGemini 4 Hydrogen (Low)\\n'") {
            $0 == "✓" && $1 == "signed in (Google)"
        }
        if !red.isEmpty { throw SelfCheckError.message("Gemini sign-in row is wrong for: \(red.joined(separator: ", "))") }
    }
}
