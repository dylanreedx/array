import Foundation

// T5 (`.plans/69`) — reactive stand-ins for `claude`, `codex app-server` and
// `pi --mode rpc`, for CHECKS ONLY. Each is a small python3 program installed as
// an executable named after the CLI, so a check that prepends its directory to
// PATH drives the PRODUCTION runner exactly as `liveResolvedCommand()` finds the
// real binary. Unlike the scripted fakes beside the older runner checks, these
// react: a steer or an interrupt that arrives mid-turn changes what the fake
// emits next, which is the behaviour the steering witnesses exist to watch.
//
// Every fake records what production sent it, next to itself:
//   argv.json        the argument vector of the latest spawn
//   config-dirs.txt  each spawn's CLAUDE_CONFIG_DIR, one per line
//   codex-homes.txt  each spawn's CODEX_HOME, one per line
//   spawn.count      how many processes were started
//   stdin.jsonl      every stdin line, verbatim, in arrival order
//   pid.txt          the pid of the latest spawn
//
// The prompt text picks the turn's shape (shared by all three):
//   TOOL        a tool call that waits ~1.5 s for a steer before finishing
//   SLOW        a tool call that waits up to 10 s, for an interrupt
//   HOLD        (claude, codex) a tool call that runs up to 10 s and takes no
//               steer until it finishes, so an interrupt finds a steer the
//               provider holds but has not consumed (live claude 2.1.291
//               lists it under `still_queued` and runs it as its next turn
//               unless the interrupt asks `cancel_queued`)
//   BACKGROUND  (claude) starts a `sleep` job in the process group, writes its
//               pid to bg.pid, reports one background task and holds the turn
//               1 s more
//   PLAIN       0.6 s of text generation with no tool boundary
//   LONG        up to 10 s of text generation with no tool boundary, for an
//               interrupt — a steer sent meanwhile stays held by Array
//   CRASH       writes a diagnostic line to stderr, then exits 3 mid-turn
//               without a result
//   VANISH      exits 0 mid-turn without a result and without a word
//   RETRY       announces a provider retry (attempt 2 of 5), holds 1.5 s,
//               then replies (pi also announces the retry's end)
//   TOOLFAIL    a tool call that fails at once, then 1.5 s more of the turn
//               before a normal reply (the agent works past a failed step)
//   EXITIDLE    (claude, pi) a normal reply, then the session process exits
//               on its own 0.3 s after the turn, writing to stderr
//   APIERROR    the provider's own in-band failure for an expired login
//               (claude: an `is_error` result whose subtype says "success";
//               codex: turn/completed failed with an error message; pi: a
//               turn_end whose stopReason is "error" with an errorMessage)
//   DELAYSTART  (combines with any shape) holds ~1.2 s before the provider's
//               own turn-start signal, after its session-ready signal, so a
//               check can sample the spawn window production really crosses
//               (codex: thread/started before turn/started; pi: the session
//               header before agent_start; claude: before system/init)
//   `child roster gap` (claude, the whole prompt) plays `replay.jsonl` as
//               a background child that leaves claude's roster before its
//               notification; the child's later frames wait for
//               `release-notification` beside the fake
//   REPLAY      (claude) plays `replay.jsonl` beside the fake verbatim: every
//               line up to its first `result` as this turn, then, 0.3 s later
//               and unprompted, the rest — the way claude carries on by itself
//               when a background child it launched reports back
//   ORPHAN      (codex) announces a sub-agent that never starts, then ends
//               the parent's turn
//   MUTECHILD   (codex) the same, with a sub-agent that starts and says no more
//   BUSYCHILD   (codex) the same, with a sub-agent that keeps writing ~3 s past
//               the parent's turn and then completes
//   DELTACHILD  (codex) BUSYCHILD, writing only command output deltas
//   anything else: a short text reply
// `exhausted.txt` beside the claude fake lists account folders (one
// `CLAUDE_CONFIG_DIR` per line, `<default>` for none) whose every turn ends
// the way claude 2.1.32x ends a turn on a used-up window: a rejected
// `rate_limit_event`, the synthetic error-tagged assistant line, an is_error
// result (`limit-line.txt` / `limit-reset.txt` replace the line and its epoch).
// Touching `wake-<session id>` beside the claude fake makes that live session
// start a turn nobody sent, and appends the id to `woke.log`.
// `argv-log.jsonl` records every spawn's arguments and account folder.
// `reject-resume` beside the fake makes claude fail `--resume` the way the real
// CLI does for a conversation that does not exist yet. `clear-queue-delay`
// (seconds) beside the pi fake delays its `clear_queue` answer, and with it
// the receipt for every steer an `abort` handed back.
public enum AgentSteeringQAFakes {
    public enum Harness: String, Sendable {
        case claude
        case codex
        case pi
    }

    /// Writes the fake for `harness` into `directory` (created if needed) as an
    /// executable named `claude`, `codex` or `pi`.
    @discardableResult
    public static func install(_ harness: Harness, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let executable = directory.appendingPathComponent(harness.rawValue)
        let body: String
        var preflight = ""
        switch harness {
        case .claude:
            body = claudeSource
            // The runner probes claude's hook surface (`--version`, `--help`)
            // before a turn. Answer before the prelude so a probe is never a
            // spawn, never rewrites argv.json and never reaches the turn log;
            // the help names no `--settings`, so the probe finds no hooks.
            preflight = claudeProbeAnswers
        case .codex: body = codexSource
        case .pi: body = piSource
        }
        try ("#!/usr/bin/env python3\n" + preflight + sharedPrelude + body)
            .write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return executable
    }

    /// Every stdin line the fake has received, parsed.
    public static func receivedFrames(in directory: URL) -> [[String: Any]] {
        guard let text = try? String(contentsOf: directory.appendingPathComponent("stdin.jsonl"), encoding: .utf8)
        else { return [] }
        return text.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    public static func spawnCount(in directory: URL) -> Int {
        let text = try? String(contentsOf: directory.appendingPathComponent("spawn.count"), encoding: .utf8)
        return Int(text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
    }

    public static func argv(in directory: URL) -> [String] {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("argv.json")),
              let argv = (try? JSONSerialization.jsonObject(with: data)) as? [String] else { return [] }
        return argv
    }

    /// Every spawn's arguments and `CLAUDE_CONFIG_DIR`, in order.
    public static func argvLog(in directory: URL) -> [(argv: [String], configDir: String)] {
        guard let text = try? String(contentsOf: directory.appendingPathComponent("argv-log.jsonl"), encoding: .utf8)
        else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let argv = object["argv"] as? [String], let dir = object["configDir"] as? String else { return nil }
            return (argv, dir)
        }
    }

    /// Each spawn's `CODEX_HOME`, in order; `<default>` when unset.
    public static func codexHomes(in directory: URL) -> [String] {
        let text = try? String(contentsOf: directory.appendingPathComponent("codex-homes.txt"), encoding: .utf8)
        return text?.split(separator: "\n").map(String.init) ?? []
    }

    /// Each spawn's `CLAUDE_CONFIG_DIR`, in order; `<default>` when unset.
    public static func configDirectories(in directory: URL) -> [String] {
        let text = try? String(contentsOf: directory.appendingPathComponent("config-dirs.txt"), encoding: .utf8)
        return text?.split(separator: "\n").map(String.init) ?? []
    }

    /// The pid of the most recently spawned fake process.
    public static func latestPid(in directory: URL) -> pid_t? {
        let text = try? String(contentsOf: directory.appendingPathComponent("pid.txt"), encoding: .utf8)
        return pid_t(text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }

    /// The pid the claude fake's BACKGROUND turn started, if any.
    public static func backgroundPid(in directory: URL) -> pid_t? {
        let text = try? String(contentsOf: directory.appendingPathComponent("bg.pid"), encoding: .utf8)
        return pid_t(text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }

    private static let sharedPrelude = #"""
import json, os, sys, threading, time, subprocess, queue

HERE = os.path.dirname(os.path.abspath(__file__))
with open(os.path.join(HERE, "argv.json"), "w") as f:
    json.dump(sys.argv[1:], f)
with open(os.path.join(HERE, "argv-log.jsonl"), "a") as f:
    f.write(json.dumps({"argv": sys.argv[1:], "configDir": os.environ.get("CLAUDE_CONFIG_DIR", "<default>")}) + "\n")
_count_path = os.path.join(HERE, "spawn.count")
try:
    with open(_count_path) as f:
        _n = int(f.read().strip() or "0")
except FileNotFoundError:
    _n = 0
with open(_count_path, "w") as f:
    f.write(str(_n + 1))
with open(os.path.join(HERE, "pid.txt"), "w") as f:
    f.write(str(os.getpid()))
with open(os.path.join(HERE, "config-dirs.txt"), "a") as f:
    f.write(os.environ.get("CLAUDE_CONFIG_DIR", "<default>") + "\n")
with open(os.path.join(HERE, "codex-homes.txt"), "a") as f:
    f.write(os.environ.get("CODEX_HOME", "<default>") + "\n")

_out_lock = threading.Lock()
def out(obj):
    with _out_lock:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()

def record(line):
    with open(os.path.join(HERE, "stdin.jsonl"), "a") as f:
        f.write(line.rstrip("\n") + "\n")

def crash():
    sys.stderr.write("fatal: lost connection to the model provider (ECONNRESET)\n")
    sys.stderr.flush()
    time.sleep(0.05)
    os._exit(3)

def exit_soon():
    def leave():
        time.sleep(0.3)
        sys.stderr.write("fatal: session store is unreadable\n")
        sys.stderr.flush()
        os._exit(2)
    threading.Thread(target=leave, daemon=True).start()

def delay_start(text):
    if "DELAYSTART" in text:
        time.sleep(1.2)

def shape(text):
    for word in ("TOOLFAIL", "TOOL", "SLOW", "HOLD", "BACKGROUND", "PLAIN", "CRASH", "LONG", "APIERROR", "VANISH", "RETRYSTUCK", "STUCK", "RETRY", "EXITIDLE", "REPLAY", "QUIET", "ARGS", "ORPHAN", "BUSYCHILD", "MUTECHILD", "DELTACHILD"):
        if word in text:
            return word
    return "TEXT"

"""#

    private static let claudeProbeAnswers = #"""
import sys as _probe_sys
if "--version" in _probe_sys.argv[1:]:
    print("0.0.0 (fake claude)")
    _probe_sys.exit(0)
if "--help" in _probe_sys.argv[1:]:
    print("fake claude: no hook surface")
    _probe_sys.exit(0)

"""#

    private static let claudeSource = #"""
SID = "00000000-0000-4000-8000-00000000c1a0"
for i, a in enumerate(sys.argv):
    if a in ("--session-id", "--resume") and i + 1 < len(sys.argv):
        SID = sys.argv[i + 1]
if "--resume" in sys.argv and os.path.exists(os.path.join(HERE, "reject-resume")):
    sys.stderr.write("No conversation found with session ID: %s\n" % SID)
    sys.stderr.flush()
    sys.exit(1)

inbox = queue.Queue()
interrupted = threading.Event()

def text_of(msg):
    content = msg.get("message", {}).get("content")
    if isinstance(content, str):
        return content
    return "\n".join(b.get("text", "") for b in content or [] if b.get("type") == "text")

def reader():
    for line in sys.stdin:
        if not line.strip():
            continue
        record(line)
        obj = json.loads(line)
        if obj.get("type") == "control_request":
            request = obj.get("request", {})
            receipt = {"still_queued": []}
            if request.get("subtype") == "interrupt":
                # The live receipt: uuid-stamped messages claude holds and has
                # not consumed survive the interrupt (and later run as their own
                # turn) unless cancel_queued asks for them to be cancelled.
                held = []
                while True:
                    try:
                        held.append(inbox.get_nowait())
                    except queue.Empty:
                        break
                stamped = [m.get("uuid") for m in held if m is not None and m.get("uuid")]
                if request.get("cancel_queued"):
                    receipt["cancelled"] = stamped
                    held = [m for m in held if m is None or not m.get("uuid")]
                else:
                    receipt["still_queued"] = stamped
                for m in held:
                    inbox.put(m)
                interrupted.set()
            out({"type": "control_response", "response": {"subtype": "success", "request_id": obj.get("request_id"), "response": receipt}})
            continue
        inbox.put(obj)
    inbox.put(None)

threading.Thread(target=reader, daemon=True).start()

def replay(msg):
    frame = {"type": "user", "message": msg.get("message"), "session_id": SID, "parent_tool_use_id": None, "isReplay": True}
    if msg.get("uuid"):
        frame["uuid"] = msg["uuid"]
    out(frame)

def result(is_error=False, subtype="success"):
    out({"type": "result", "subtype": subtype, "is_error": is_error, "session_id": SID,
         "usage": {"input_tokens": 3, "output_tokens": 2}})

def say(text):
    out({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": text}]}, "parent_tool_use_id": None, "session_id": SID})

def account_exhausted():
    try:
        with open(os.path.join(HERE, "exhausted.txt")) as f:
            listed = [l.strip() for l in f if l.strip()]
    except FileNotFoundError:
        return False
    return os.environ.get("CLAUDE_CONFIG_DIR", "<default>") in listed

def read_beside(name, default):
    path = os.path.join(HERE, name)
    if not os.path.exists(path):
        return default
    with open(path) as f:
        return f.read().strip()

def run_turn(msg):
    text = text_of(msg)
    if text.startswith("CRON "):
        with open(os.path.join(HERE, "cron.jsonl")) as f:
            frames = [json.loads(l) for l in f if l.strip()]
        out({"type": "system", "subtype": "init", "session_id": SID, "model": "fixture-claude"})
        for frame in (frames[2:] if "DELETE" in text else frames[:2]):
            out(frame)
        result()
        return
    if text == "child roster gap":
        # Plays replay.jsonl as a background child that leaves claude's roster
        # BEFORE its notification: the launching turn ends, the roster empties,
        # and the rest of the capture (the child's frames and its
        # task_notification) waits for `release-notification` beside the fake.
        with open(os.path.join(HERE, "replay.jsonl")) as f:
            lines = [l for l in f if l.strip()]
        cut = next(i for i, l in enumerate(lines) if json.loads(l).get("type") == "result") + 1
        for l in lines[:cut]:
            out(json.loads(l))
        out({"type": "system", "subtype": "background_tasks_changed", "tasks": []})
        def after_release():
            release = os.path.join(HERE, "release-notification")
            while not os.path.exists(release):
                time.sleep(0.02)
            for l in lines[cut:]:
                out(json.loads(l))
        threading.Thread(target=after_release, daemon=True).start()
        return
    light_review = "LIGHTREVIEW" in text and "--agents" in sys.argv
    if light_review or shape(text) == "REPLAY":
        with open(os.path.join(HERE, "replay.jsonl")) as f:
            lines = [l for l in f if l.strip()]
        cut = next(i for i, l in enumerate(lines) if json.loads(l).get("type") == "result") + 1
        for l in lines[:cut]:
            out(json.loads(l))
        def later():
            time.sleep(0.3)
            for l in lines[cut:]:
                out(json.loads(l))
        threading.Thread(target=later, daemon=True).start()
        return
    delay_start(text)
    out({"type": "system", "subtype": "init", "session_id": SID, "cwd": os.getcwd(), "model": "fake-claude", "slash_commands": ["compact"]})
    replay(msg)
    kind = shape(text)
    if os.path.exists(os.path.join(HERE, "remember-session")):
        history = os.path.join(HERE, "history-" + SID)
        if "helper follow-up" in text:
            if os.path.exists(history):
                with open(history) as f:
                    first_turn = f.read()
                if "helper first turn" in first_turn:
                    out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                         "delta": {"type": "text_delta", "text": "remembered the first turn"}},
                         "parent_tool_use_id": None, "session_id": SID})
                    result()
                    return
            result(True, "error_during_execution")
            return
        with open(history, "a") as f:
            f.write(text + "\n")
    if text == "tool finishing after result":
        tool_id = "toolu_draining"
        out({"type": "assistant", "message": {"role": "assistant", "content": [
             {"type": "tool_use", "id": tool_id, "name": "Bash", "input": {"command": "true"}}]},
             "parent_tool_use_id": None, "session_id": SID})
        result()

        def finish_tool():
            release = os.path.join(HERE, "finish-tool")
            while not os.path.exists(release):
                time.sleep(0.02)
            out({"type": "user", "message": {"role": "user", "content": [
                 {"type": "tool_result", "tool_use_id": tool_id, "is_error": False, "content": "done"}]},
                 "parent_tool_use_id": None, "session_id": SID})
        threading.Thread(target=finish_tool, daemon=True).start()
        return
    if account_exhausted():
        line = read_beside("limit-line.txt", "You've hit your 5-hour limit \u00b7 resets 1:40am (America/Toronto)")
        reset = int(read_beside("limit-reset.txt", "0") or "0")
        info = {"status": "rejected", "rateLimitType": "five_hour", "overageStatus": "rejected", "isUsingOverage": False}
        if reset:
            info["resetsAt"] = reset
        out({"type": "rate_limit_event", "rate_limit_info": info, "session_id": SID})
        out({"type": "assistant", "message": {"id": "msg_synthetic", "model": "<synthetic>", "role": "assistant",
             "content": [{"type": "text", "text": line}]}, "parent_tool_use_id": None, "session_id": SID, "error": "rate_limit"})
        out({"type": "result", "subtype": "success", "is_error": True, "session_id": SID, "result": line,
             "usage": {"input_tokens": 0, "output_tokens": 0}})
        return
    if kind == "CRASH":
        crash()
    if kind == "VANISH":
        os._exit(0)
    if kind == "TOOLFAIL":
        out({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "tool_use", "id": "toolu_fail", "name": "Bash", "input": {"command": "false"}}]}, "parent_tool_use_id": None, "session_id": SID})
        out({"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "toolu_fail", "is_error": True, "content": "exit 1"}]}, "parent_tool_use_id": None, "session_id": SID})
        time.sleep(1.5)
    if kind in ("STUCK", "RETRYSTUCK"):
        # A turn that never ends and takes no interrupt: only a kill ends it.
        if kind == "RETRYSTUCK":
            out({"type": "system", "subtype": "api_retry", "attempt": 2, "max_retries": 10, "retry_delay_ms": 600000,
                 "error_status": 429, "error": "rate_limit_error", "session_id": SID})
        while True:
            time.sleep(0.05)
    if kind in ("QUIET", "ARGS"):
        # QUIET writes nothing until `quiet-release` appears beside the fake;
        # ARGS streams tool arguments (frames Array turns into no event).
        # Neither takes an interrupt while it waits.
        out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "working "}}, "parent_tool_use_id": None, "session_id": SID})
        release = os.path.join(HERE, "quiet-release")
        while not os.path.exists(release):
            if kind == "ARGS":
                out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": "x"}}, "parent_tool_use_id": None, "session_id": SID})
            time.sleep(0.2)
        say("back")
        result()
        return
    if kind == "RETRY":
        out({"type": "system", "subtype": "api_retry", "attempt": 2, "max_retries": 5, "retry_delay_ms": 3000,
             "error_status": 529, "error": "overloaded_error", "session_id": SID})
        time.sleep(1.5)
    if kind == "EXITIDLE":
        say("ok")
        result()
        exit_soon()
        return
    if kind == "APIERROR":
        out({"type": "result", "subtype": "success", "is_error": True, "session_id": SID,
             "result": "API Error: 401 {\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"OAuth token has expired.\"}}",
             "usage": {"input_tokens": 0, "output_tokens": 0}})
        return
    if text.startswith("/compact"):
        out({"type": "system", "subtype": "compact_boundary", "session_id": SID, "compact_metadata": {"trigger": "manual", "pre_tokens": 1000, "post_tokens": 100}})
        result()
        return
    if kind == "BACKGROUND":
        job = subprocess.Popen(["sleep", "30"])
        with open(os.path.join(HERE, "bg.pid"), "w") as f:
            f.write(str(job.pid))
        out({"type": "system", "subtype": "background_tasks_changed", "tasks": [{"task_id": "bg-1", "description": "sleep"}]})
        time.sleep(1.0)
    if kind in ("TOOL", "SLOW"):
        interrupted.clear()
        out({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "tool_use", "id": "toolu_fake", "name": "Bash", "input": {"command": "true"}}]}, "parent_tool_use_id": None, "session_id": SID})
        deadline = time.time() + (10 if kind == "SLOW" else 1.5)
        steer = None
        while time.time() < deadline:
            if interrupted.is_set():
                out({"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "toolu_fake", "is_error": True, "content": "declined"}]}, "parent_tool_use_id": None, "session_id": SID})
                result(True, "error_during_execution")
                return
            try:
                steer = inbox.get(timeout=0.05)
            except queue.Empty:
                continue
            if steer is None:
                os._exit(0)
            break
        out({"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "toolu_fake", "is_error": False, "content": "done"}]}, "parent_tool_use_id": None, "session_id": SID})
        if steer is not None:
            replay(steer)
            say("steered: " + text_of(steer))
    if kind == "HOLD":
        interrupted.clear()
        out({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "tool_use", "id": "toolu_hold", "name": "Bash", "input": {"command": "true"}}]}, "parent_tool_use_id": None, "session_id": SID})
        deadline = time.time() + 10
        while time.time() < deadline:
            if interrupted.is_set():
                out({"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "toolu_hold", "is_error": True, "content": "declined"}]}, "parent_tool_use_id": None, "session_id": SID})
                result(True, "error_during_execution")
                return
            time.sleep(0.02)
        out({"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "toolu_hold", "is_error": False, "content": "done"}]}, "parent_tool_use_id": None, "session_id": SID})
    if kind == "PLAIN":
        time.sleep(0.6)
    if kind == "LONG":
        interrupted.clear()
        deadline = time.time() + 10
        while time.time() < deadline:
            if interrupted.is_set():
                result(True, "error_during_execution")
                return
            time.sleep(0.02)
    say("ok")
    result()

# A turn the CLI starts by itself (its own scheduled wakeup): touching
# `wake-<session id>` beside the fake queues one, as long as this process lives.
def wake_watch():
    path = os.path.join(HERE, "wake-" + SID)
    while True:
        if os.path.exists(path):
            os.remove(path)
            with open(os.path.join(HERE, "woke.log"), "a") as f:
                f.write(SID + "\n")
            inbox.put({"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": "PLAIN scheduled wakeup"}]}})
        time.sleep(0.05)
threading.Thread(target=wake_watch, daemon=True).start()

while True:
    msg = inbox.get()
    if msg is None:
        break
    run_turn(msg)
"""#

    private static let codexSource = #"""
THREAD = "codex-fake-thread"
state = {"turn": None, "n": 0}
steered = queue.Queue()
interrupted = threading.Event()
lock = threading.Lock()

def reply(obj, result=None, error=None):
    if obj.get("id") is None:
        return
    if error is not None:
        out({"id": obj["id"], "error": error})
    else:
        out({"id": obj["id"], "result": result or {}})

def take_steer(turn_id, timeout=None):
    text, client_id = steered.get(timeout=timeout)
    if os.path.exists(os.path.join(HERE, "suppress-steer-receipts")):
        return text
    out({"method": "item/started", "params": {"threadId": THREAD, "turnId": turn_id, "startedAtMs": 1,
         "item": {"type": "userMessage", "id": "input-" + str(client_id), "clientId": client_id,
                  "content": [{"type": "text", "text": text}]}}})
    return text

def run_turn(turn_id, text):
    delay_start(text)
    out({"method": "turn/started", "params": {"threadId": THREAD, "turn": {"id": turn_id}}})
    kind = shape(text)
    if kind == "CRASH":
        crash()
    if kind == "VANISH":
        os._exit(0)
    if kind == "TOOLFAIL":
        out({"method": "item/started", "params": {"threadId": THREAD, "turnId": turn_id, "item": {"id": "cmd-fail", "type": "commandExecution", "command": "false"}}})
        out({"method": "item/completed", "params": {"threadId": THREAD, "turnId": turn_id, "item": {"id": "cmd-fail", "type": "commandExecution", "status": "failed", "exitCode": 1}}})
        time.sleep(1.5)
    if kind == "RETRY":
        out({"method": "error", "params": {"threadId": THREAD, "turnId": turn_id,
             "error": {"message": "Reconnecting... 2/5"}, "willRetry": True}})
        time.sleep(1.5)
    if kind == "APIERROR":
        with lock:
            state["turn"] = None
        out({"method": "turn/completed", "params": {"threadId": THREAD, "turn": {"id": turn_id, "status": "failed",
             "error": {"message": "unexpected status 401 Unauthorized: your access token has expired", "codexErrorInfo": "unauthorized"}}}})
        return
    status = "completed"
    if kind in ("TOOL", "SLOW"):
        interrupted.clear()
        out({"method": "item/started", "params": {"threadId": THREAD, "turnId": turn_id, "item": {"id": "cmd-fake", "type": "commandExecution", "command": "true"}}})
        deadline = time.time() + (10 if kind == "SLOW" else 1.5)
        while time.time() < deadline:
            if interrupted.is_set():
                status = "interrupted"
                break
            try:
                steer = take_steer(turn_id, timeout=0.05)
                out({"method": "item/agentMessage/delta", "params": {"threadId": THREAD, "turnId": turn_id, "itemId": "msg-steer", "delta": "steered: " + steer}})
                break
            except queue.Empty:
                continue
        out({"method": "item/completed", "params": {"threadId": THREAD, "turnId": turn_id, "item": {"id": "cmd-fake", "type": "commandExecution", "status": "completed"}}})
    if kind == "HOLD":
        # turn/steer is answered at once, but the steered input is only applied
        # after the command; an interrupt first leaves it unapplied.
        interrupted.clear()
        out({"method": "item/started", "params": {"threadId": THREAD, "turnId": turn_id, "item": {"id": "cmd-hold", "type": "commandExecution", "command": "true"}}})
        deadline = time.time() + 10
        while time.time() < deadline and not interrupted.is_set():
            time.sleep(0.02)
        out({"method": "item/completed", "params": {"threadId": THREAD, "turnId": turn_id, "item": {"id": "cmd-hold", "type": "commandExecution", "status": "completed"}}})
        if interrupted.is_set():
            status = "interrupted"
        else:
            while not steered.empty():
                out({"method": "item/agentMessage/delta", "params": {"threadId": THREAD, "turnId": turn_id, "itemId": "msg-steer", "delta": "steered: " + take_steer(turn_id)}})
    child = "codex-fake-child-" + turn_id
    if kind in ("ORPHAN", "BUSYCHILD", "MUTECHILD", "DELTACHILD"):
        out({"method": "item/started", "params": {"threadId": THREAD, "turnId": turn_id, "item": {"id": "call-" + child,
             "type": "subAgentActivity", "kind": "started", "agentPath": "/root/helper", "agentThreadId": child}}})
        if kind != "ORPHAN":
            out({"method": "turn/started", "params": {"threadId": child, "turn": {"id": "child-" + turn_id}}})
    if kind in ("QUIET", "ARGS"):
        # QUIET writes nothing until `quiet-release` appears beside the fake;
        # ARGS writes notifications Array turns into no event.
        deadline = time.time() + 30
        while time.time() < deadline and not os.path.exists(os.path.join(HERE, "quiet-release")):
            if kind == "ARGS":
                out({"method": "codex/fake/heartbeat", "params": {"threadId": THREAD}})
            time.sleep(0.2)
    if kind == "PLAIN":
        time.sleep(0.6)
    if kind == "LONG":
        interrupted.clear()
        deadline = time.time() + 10
        while time.time() < deadline and not interrupted.is_set():
            time.sleep(0.02)
        if interrupted.is_set():
            status = "interrupted"
    with lock:
        state["turn"] = None
    out({"method": "turn/completed", "params": {"threadId": THREAD, "turn": {"id": turn_id, "status": status}}})
    if kind in ("BUSYCHILD", "DELTACHILD"):
        # DELTACHILD writes only command output, which Array turns into no event.
        method = "item/agentMessage/delta" if kind == "BUSYCHILD" else "item/commandExecution/outputDelta"
        for _ in range(12):
            time.sleep(0.25)
            out({"method": method, "params": {"threadId": child, "turnId": "child-" + turn_id, "itemId": "msg-child", "delta": "."}})
        out({"method": "turn/completed", "params": {"threadId": child, "turn": {"id": "child-" + turn_id, "status": "completed"}}})

for line in sys.stdin:
    if not line.strip():
        continue
    record(line)
    obj = json.loads(line)
    method = obj.get("method")
    params = obj.get("params") or {}
    if method == "thread/start":
        reply(obj, {"thread": {"id": THREAD}})
        out({"method": "thread/started", "params": {"thread": {"id": THREAD}}})
    elif method == "turn/start":
        with lock:
            state["n"] += 1
            turn_id = "turn-%d" % state["n"]
            state["turn"] = turn_id
        reply(obj, {"turn": {"id": turn_id}})
        text = "".join(i.get("text", "") for i in params.get("input", []))
        threading.Thread(target=run_turn, args=(turn_id, text), daemon=True).start()
    elif method == "turn/steer":
        with lock:
            active = state["turn"]
        if active is None or params.get("expectedTurnId") != active:
            reply(obj, error={"code": -32600, "message": "no active turn to steer"})
        else:
            if not os.path.exists(os.path.join(HERE, "drop-steer-ack")):
                reply(obj, {"turnId": active})
            steered.put(("".join(i.get("text", "") for i in params.get("input", [])), params.get("clientUserMessageId")))
    elif method == "turn/interrupt":
        interrupted.set()
        reply(obj, {})
    else:
        reply(obj, {})
time.sleep(0.2)
"""#

    private static let piSource = #"""
state = {"active": False, "steering": [], "announced": False}
lock = threading.Lock()
steer_arrived = threading.Event()
aborted = threading.Event()
idle = threading.Event()
idle.set()

def respond(obj, success=True, data=None, error=None):
    frame = {"type": "response", "id": obj.get("id"), "command": obj.get("type"), "success": success}
    if data is not None:
        frame["data"] = data
    if error is not None:
        frame["error"] = error
    out(frame)

def queue_update():
    with lock:
        steering = list(state["steering"])
    out({"type": "queue_update", "steering": steering, "followUp": []})

def finish(reason):
    out({"type": "turn_end", "message": {"role": "assistant", "stopReason": reason}})
    out({"type": "agent_end", "willRetry": False})
    with lock:
        state["active"] = False
    out({"type": "agent_settled"})
    idle.set()

def run_turn(text):
    delay_start(text)
    out({"type": "agent_start"})
    out({"type": "turn_start"})
    kind = shape(text)
    if kind == "CRASH":
        crash()
    if kind == "VANISH":
        os._exit(0)
    if kind == "TOOLFAIL":
        out({"type": "tool_execution_start", "toolCallId": "tc-fail", "toolName": "bash", "args": {"command": "false"}})
        out({"type": "tool_execution_end", "toolCallId": "tc-fail", "toolName": "bash", "isError": True})
        time.sleep(1.5)
    if kind == "RETRY":
        out({"type": "auto_retry_start", "attempt": 2, "maxAttempts": 5, "delayMs": 3000, "errorMessage": "overloaded"})
        time.sleep(1.5)
        out({"type": "auto_retry_end", "success": True, "attempt": 2})
    if kind == "EXITIDLE":
        finish("stop")
        exit_soon()
        return
    if kind == "APIERROR":
        out({"type": "turn_end", "message": {"role": "assistant", "stopReason": "error",
             "errorMessage": "401 Unauthorized: OAuth token expired for provider openai-codex"}})
        out({"type": "agent_end", "willRetry": False})
        with lock:
            state["active"] = False
        out({"type": "agent_settled"})
        idle.set()
        return
    if kind in ("TOOL", "SLOW"):
        out({"type": "tool_execution_start", "toolCallId": "tc-fake", "toolName": "bash", "args": {"command": "true"}})
        deadline = time.time() + (10 if kind == "SLOW" else 1.5)
        # A SLOW tool keeps a steer waiting in pi's queue, so an abort finds it.
        while time.time() < deadline and not aborted.is_set() and not (kind == "TOOL" and steer_arrived.is_set()):
            time.sleep(0.02)
        if aborted.is_set():
            finish("aborted")
            return
        out({"type": "tool_execution_end", "toolCallId": "tc-fake", "toolName": "bash", "isError": False})
        with lock:
            taken = list(state["steering"])
            state["steering"] = []
        if taken:
            queue_update()
            for steer in taken:
                out({"type": "message_update", "assistantMessageEvent": {"type": "text_delta", "contentIndex": 0, "delta": "steered: " + steer}})
    if kind == "PLAIN":
        time.sleep(0.6)
    if kind == "LONG":
        deadline = time.time() + 10
        while time.time() < deadline and not aborted.is_set():
            time.sleep(0.02)
        if aborted.is_set():
            finish("aborted")
            return
    finish("stop")

for line in sys.stdin:
    if not line.strip():
        continue
    record(line)
    obj = json.loads(line)
    kind = obj.get("type")
    if kind == "prompt":
        with lock:
            announce = not state["announced"]
            state["announced"] = True
            state["active"] = True
        if announce:
            # pi's session header: the session-ready signal production reads
            # before the first agent_start.
            out({"type": "session", "id": "pi-fake-session", "cwd": os.getcwd()})
        idle.clear()
        aborted.clear()
        steer_arrived.clear()
        respond(obj)
        threading.Thread(target=run_turn, args=(obj.get("message", ""),), daemon=True).start()
    elif kind == "steer":
        with lock:
            active = state["active"]
            if active:
                state["steering"].append(obj.get("message", ""))
        if not active:
            respond(obj, False, error="no active run")
            continue
        queue_update()
        respond(obj)
        steer_arrived.set()
    elif kind == "abort":
        aborted.set()
        idle.wait(5)
        respond(obj)
    elif kind == "clear_queue":
        # `clear-queue-delay` beside the fake (seconds) holds pi's answer back,
        # so a check can make a steer's receipt arrive late.
        try:
            with open(os.path.join(HERE, "clear-queue-delay")) as f:
                time.sleep(float(f.read().strip() or "0"))
        except FileNotFoundError:
            pass
        with lock:
            cleared = list(state["steering"])
            state["steering"] = []
        queue_update()
        respond(obj, data={"steering": cleared, "followUp": []})
    elif kind == "get_commands":
        respond(obj, data={"commands": []})
    else:
        respond(obj, data={})
time.sleep(0.2)
"""#
}
