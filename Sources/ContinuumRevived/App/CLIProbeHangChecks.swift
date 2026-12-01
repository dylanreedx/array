import ContinuumRevivedCore
import Foundation

/// `--cli-probe-hang-check`: a CLI that will not exit cannot keep readiness at
/// "Checking…". The real catalogue refresh probes fake `claude`, `codex` and
/// `pi` executables on PATH, with the shipped timeout.
func runCLIProbeHangChecks() throws {
    struct Failure: Error, CustomStringConvertible { let description: String }
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent("array-probe-hang-\(UUID().uuidString)", isDirectory: true)
    let bin = root.appendingPathComponent("bin", isDirectory: true)
    try fileManager.createDirectory(at: bin, withIntermediateDirectories: true)
    let saved = ["PATH", "CLAUDE_CONFIG_DIR", "CODEX_HOME"].map { ($0, ProcessInfo.processInfo.environment[$0]) }
    setenv("PATH", "\(bin.path):/usr/bin:/bin", 1)
    setenv("CLAUDE_CONFIG_DIR", root.appendingPathComponent("claude-config").path, 1)
    setenv("CODEX_HOME", root.appendingPathComponent("codex-home").path, 1)
    let pids = root.appendingPathComponent("pids")
    func started() -> [pid_t] {
        ((try? String(contentsOf: pids, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0) }
    }
    defer {
        for pid in started() { _ = kill(pid, SIGKILL) }
        for (key, value) in saved { if let value { setenv(key, value, 1) } else { unsetenv(key) } }
        try? fileManager.removeItem(at: root)
    }
    func install(_ name: String, _ body: String) throws {
        let url = bin.appendingPathComponent(name)
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
    let record = "echo $$ >> '\(pids.path)'"
    let helper = "sleep 60 &\necho $! >> '\(pids.path)'"
    // claude ignores SIGTERM; codex answers and exits but its helper keeps the
    // output open; pi and its helper both ignore SIGTERM.
    try install("claude", "trap '' TERM\n\(record)\nwhile :; do sleep 1; done")
    try install("codex", "if [ \"$1\" = login ]; then\n\(helper)\necho 'Logged in using ChatGPT' >&2\nexit 0\nfi\nexit 1")
    try install("pi", "trap '' TERM\n\(record)\n\(helper)\nwait\nwhile :; do sleep 1; done")

    // A Mac asleep mid-probe: wall time passes, awake time does not, and a
    // CLI that takes longer than the timeout by the wall clock is not killed.
    let awake = AgentModelCatalog.probeUptime
    AgentModelCatalog.probeUptime = { 1_000 }
    try install("codex-slept", "sleep 1.5\necho 'Logged in using ChatGPT' >&2")
    let slept = AgentModelCatalog()
    slept.probeCodexBackend(command: .init(executable: bin.appendingPathComponent("codex-slept").path, prefixArgs: []), timeout: 0.4)
    AgentModelCatalog.probeUptime = awake
    guard slept.snapshot(for: .codex).readiness == .ready else {
        throw Failure(description: "a probe that slept through its deadline reads as \(slept.snapshot(for: .codex).readiness)")
    }
    print("cli-probe-hang-check: time asleep does not end a probe: PASS")

    let catalog = AgentModelCatalog()
    func readiness() -> [HarnessReadiness] { [AgentHarness.claudeCode, .codex, .pi].map { catalog.snapshot(for: $0).readiness } }
    func waitFor(_ message: @autoclosure () -> String, timeout: TimeInterval, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw Failure(description: message())
    }

    let began = Date()
    catalog.enableLiveRefresh()
    try waitFor("readiness never settled (claude, codex, pi): \(readiness())", timeout: 14) { !readiness().contains(.checking) }
    let took = Date().timeIntervalSince(began)
    let silent = HarnessReadiness.unavailable("not responding")
    guard readiness() == [silent, .ready, silent] else {
        throw Failure(description: "settled as \(readiness())")
    }
    print("cli-probe-hang-check: settled in \(String(format: "%.1f", took)) s: PASS")
    guard !started().isEmpty else { throw Failure(description: "no fake process was recorded") }
    try waitFor("probe processes survived: \(started().filter { kill($0, 0) == 0 })", timeout: 5) {
        started().allSatisfy { kill($0, 0) != 0 }
    }
    print("cli-probe-hang-check: no probe process survives: PASS")

    try install("claude", "echo '{\"loggedIn\":true}'")
    try waitFor("the next refresh never started", timeout: 5) { catalog.requestRefresh(minimumInterval: 0) }
    try waitFor("a recovered CLI stayed \(readiness())", timeout: 14) { catalog.snapshot(for: .claudeCode).readiness == .ready }
    // The second refresh's own hung `pi` is ended too, before the fakes go.
    try waitFor("the second refresh left a process: \(started().filter { kill($0, 0) == 0 })", timeout: 14) {
        started().allSatisfy { kill($0, 0) != 0 }
    }
    print("cli-probe-hang-check: a recovered CLI reads as ready on the next refresh: PASS")
    print("cli-probe-hang-check: PASS")
}
