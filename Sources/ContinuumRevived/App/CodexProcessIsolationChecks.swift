import ContinuumRevivedCore
import Darwin
import Foundation

/// A supervisor-level control for the dedicated-host policy. The fake implements
/// the app-server wire protocol and records the settings it actually receives.
@MainActor
func runCodexProcessIsolationChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }

    func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }

    func waitFor(_ message: @autoclosure () -> String, _ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(description: message())
    }

    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("continuum-codex-process-\(UUID())")
    let firstCWD = root.appendingPathComponent("first")
    let secondCWD = root.appendingPathComponent("second")
    let codexHome = root.appendingPathComponent("codex-home")
    let bin = root.appendingPathComponent("bin")
    for directory in [firstCWD, secondCWD, codexHome, bin] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let oldPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    let oldTransport = ProcessInfo.processInfo.environment["CONTINUUM_CODEX_TRANSPORT"]
    setenv("PATH", "\(bin.path):\(oldPath)", 1)
    setenv("CONTINUUM_CODEX_TRANSPORT", "app-server", 1)
    defer {
        setenv("PATH", oldPath, 1)
        if let oldTransport { setenv("CONTINUUM_CODEX_TRANSPORT", oldTransport, 1) }
        else { unsetenv("CONTINUUM_CODEX_TRANSPORT") }
        try? FileManager.default.removeItem(at: root)
    }
    let fake = bin.appendingPathComponent("codex")
    try codexProcessFixture.write(to: fake, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    try expect(CodexAgentRunner.liveResolvedCommand().executable == fake.path, "Codex fixture resolution failed")
    let log = bin.appendingPathComponent("wire.jsonl")
    func frames() -> [[String: Any]] {
        guard let body = try? String(contentsOf: log, encoding: .utf8) else { return [] }
        return body.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }
    func launches(at cwd: URL) -> [[String: Any]] {
        let expected = cwd.resolvingSymlinksInPath().standardizedFileURL.path
        return frames().filter { row in
            guard row["event"] as? String == "launch", let path = row["cwd"] as? String else { return false }
            let actual = URL(fileURLWithPath: path, isDirectory: true)
            return actual.resolvingSymlinksInPath().standardizedFileURL.path == expected
        }
    }
    func traceEvents() -> [String] { frames().compactMap { $0["event"] as? String } }
    func pid(of row: [String: Any]?) -> pid_t? { (row?["pid"] as? NSNumber)?.int32Value }
    func isDead(_ pid: pid_t) -> Bool { kill(pid, 0) == -1 && errno == ESRCH }

    let supervisor = AgentSupervisor(
        store: AgentStore(applicationSupportDirectory: root),
        makeRunner: { launch in
            var signed = launch
            signed.accountConfigDirectory = codexHome.path
            return AgentSupervisor.productionRunner(for: signed)
        },
        codexRestoredContextSnapshot: { _ in nil })
    defer { supervisor.stopAll() }
    let first = supervisor.spawn(role: nil, prompt: nil, cwd: firstCWD, harness: .codex,
                                 model: "openai-codex/gpt-5.6-sol", thinking: "low", projectRoot: root)
    let second = supervisor.spawn(role: nil, prompt: nil, cwd: secondCWD, harness: .codex,
                                  model: "openai-codex/gpt-5.6-sol", thinking: "low", projectRoot: root)
    try expect(supervisor.send("hold second", to: second), "second Codex send refused")
    try await waitFor("second Codex turn did not start, thread \(supervisor.records[second]?.codexThreadId ?? "unset"), events \(traceEvents())") {
        supervisor.records[second]?.codexThreadId == "thread-second" && supervisor.turnSnapshot(for: second)?.state == .working
    }
    try expect(supervisor.send("hold first", to: first), "first Codex send refused")
    try await waitFor("first Codex turn did not start, thread \(supervisor.records[first]?.codexThreadId ?? "unset"), events \(traceEvents())") {
        supervisor.records[first]?.codexThreadId == "thread-first" && supervisor.turnSnapshot(for: first)?.state == .working
    }

    guard let firstPID = pid(of: launches(at: firstCWD).first),
          let secondPID = pid(of: launches(at: secondCWD).first) else {
        let directories = frames().compactMap { $0["cwd"] as? String }
        throw Failure(description: "each Codex app-server must start in its own working directory, got \(directories)")
    }
    try expect(firstPID != secondPID, "independent Codex agents shared a process")
    for row in [launches(at: firstCWD).first, launches(at: secondCWD).first].compactMap({ $0 }) {
        let argv = row["argv"] as? [String] ?? []
        try expect(row["home"] as? String == codexHome.path
                   && argv.contains("sandbox_mode=\(CodexCLIBackend.sandboxMode)"),
                   "Codex launch lost its account home or process sandbox")
    }
    supervisor.stop(first)
    try await waitFor("stopped Codex process remained live") { !supervisor.isRunning(first) && isDead(firstPID) }
    try expect(supervisor.isRunning(second) && !isDead(secondPID), "stopping one Codex agent stopped its peer")

    try expect(supervisor.send("crash first", to: first), "first Codex resume refused")
    try await waitFor("crashed Codex turn did not settle") {
        launches(at: firstCWD).count == 2 && !supervisor.isRunning(first)
    }
    try expect(supervisor.isRunning(second) && !isDead(secondPID), "crashing one Codex agent stopped its peer")

    try Data().write(to: bin.appendingPathComponent("release-thread-second"))
    try await waitFor("finished Codex process lingered after idle") { !supervisor.isRunning(second) && isDead(secondPID) }
    try expect(supervisor.records[second]?.latestTerminalEvent?.outcome == .succeeded, "untouched Codex turn did not succeed")

    for (id, cwd) in [(first, firstCWD), (second, secondCWD)] {
        let before = launches(at: cwd).count
        let previousTurn = supervisor.records[id]?.latestTerminalEvent?.turnID
        try expect(supervisor.send("finish", to: id), "Codex follow-up refused")
        try await waitFor("Codex follow-up did not settle and exit") {
            guard let pid = pid(of: launches(at: cwd).last) else { return false }
            let terminal = supervisor.records[id]?.latestTerminalEvent
            return launches(at: cwd).count == before + 1 && !supervisor.isRunning(id) && isDead(pid)
                && terminal?.outcome == .succeeded && terminal?.turnID != previousTurn
        }
    }
    let resumes = frames().filter { $0["event"] as? String == "resume" }
    try expect(resumes.compactMap { $0["thread"] as? String } == ["thread-first", "thread-first", "thread-second"],
               "a Codex follow-up resumed the wrong conversation")
    print("Codex process isolation passed: distinct working directories and PIDs, stop and crash isolation, own-thread resume, and idle exit")
}

private let codexProcessFixture = #"""
#!/usr/bin/env python3
import json
import os
import sys
import threading
import time

if "app-server" not in sys.argv:
    print("codex-cli 0.0.0 (Array fixture)")
    sys.exit(0)

here = os.path.dirname(os.path.abspath(__file__))
wire = os.path.join(here, "wire.jsonl")
write_lock = threading.Lock()
stopping = threading.Event()
thread_id = None
n = 0

def log(event, **fields):
    with open(wire, "a") as handle:
        handle.write(json.dumps({"event": event, "pid": os.getpid(), **fields}) + "\n")

def send(message):
    with write_lock:
        print(json.dumps(message), flush=True)

def run_turn(thread, turn, text):
    send({"method": "turn/started", "params": {"threadId": thread, "turn": {"id": turn}}})
    if "crash first" in text:
        os._exit(42)
    if "hold " in text:
        release = os.path.join(here, "release-" + thread)
        while not stopping.is_set() and not os.path.exists(release):
            time.sleep(0.02)
    status = "interrupted" if stopping.is_set() else "completed"
    send({"method": "turn/completed", "params": {"threadId": thread, "turn": {"id": turn, "status": status}}})

log("launch", cwd=os.getcwd(), home=os.environ.get("CODEX_HOME"), argv=sys.argv[1:])
for line in sys.stdin:
    message = json.loads(line)
    if "id" not in message:
        continue
    params = message.get("params") or {}
    method = message.get("method")
    result = {}
    if method == "thread/start":
        thread_id = "thread-" + os.path.basename(params["cwd"])
        result = {"thread": {"id": thread_id}}
    if method == "thread/resume":
        thread_id = params["threadId"]
        log("resume", thread=thread_id)
        result = {"thread": {"id": thread_id}}
    if method == "turn/start":
        n += 1
        result = {"turn": {"id": f"fixture-turn-{os.getpid()}-{n}"}}
    if method == "turn/interrupt":
        stopping.set()
    send({"id": message["id"], "result": result})
    if method == "thread/start":
        send({"method": "thread/started", "params": {"thread": {"id": thread_id}}})
    if method == "turn/start":
        text = "".join(item.get("text", "") for item in params.get("input", []))
        thread = params.get("threadId", thread_id)
        threading.Thread(target=run_turn, args=(thread, result["turn"]["id"], text), daemon=True).start()
"""#
