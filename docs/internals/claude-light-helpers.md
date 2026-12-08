# Claude light helpers experiment

`CONTINUUM_CLAUDE_LIGHT_HELPERS=1` registers `array-light-reviewer` when Array
starts a Free root Claude session. New process launches pick up the setting.
The reviewer's CLI definition inherits the lead's model and checkout, allows
`Read`, `Grep` and `Glob`, and caps the conversation at eight model turns.
A lead can use it for brief research, review and static checks. The lead and
all its light helpers run in the same unmodified, logged-in Claude process.

The experiment is off by default. It leaves Managed mode and Array's
`array_delegate` operation as they were. Use a separately managed helper for
builds, writes, a board assignment, a different model, CLI, account or worktree,
or direct interaction from an Array composer. Those jobs need independent
execution or result custody. A light helper is a read-only observed child,
with a sidebar row, an openable tile, its streamed transcript and terminal
status. Claude returns its result to the lead through its own `Agent` tool.
Array does not start a second conversation or issue a second delivery through
its durable helper queue.

## Claude Code capabilities and Array's current path

| Question | Claude Code | Array experiment |
| --- | --- | --- |
| Own model | A custom subagent can name a model or inherit. Account and operator policy still apply. | Inherit. The existing mirror records the parent's model. |
| Own checkout or working directory | A normal child inherits the lead's CWD. Per-command `cd` stays local to that command. `isolation: worktree` creates a Claude-managed worktree. | Uses the existing launch directory and no worktree. Arbitrary CWD and Array's checkout lease are outside the prototype. |
| Stop only the child | Claude offers `TaskStop` and documents SDK `stop_task` and the interactive `/tasks` stop action. | A mirrored tile has no Stop control. Array currently binds its headless cancellation to the parent runner. |
| Message again | Claude can resume an addressable custom child by agent ID through `SendMessage`. | No child composer. The mirror keys an observed run by its spawning tool-use ID, which does not establish stable resumed-child identity. |
| Outlive a turn | Background children can report via a later turn while the session process remains alive. | Existing child/background tracking holds the process while work is pending. The prototype does not actively schedule background review. |
| Outlive a process close | A saved child transcript can resume from the same lead session by agent ID. This resumes the conversation, and a new run must do further work. | A running mirrored child whose parent ends is marked interrupted. The saved transcript can remain viewable, with no automatic restart or duplicate result promise. |
| Parent compacts | Child transcript is stored separately and survives. After a process restart, names created before the last lead compaction may need to be resolved again by agent ID. | Array sends `/compact` to the pooled CLI when available. A replacement or compaction timeout that stops the lead can interrupt live native children. Compaction overlapping a live reviewer is unverified. |

References for Claude's contract are the [subagents documentation](https://code.claude.com/docs/en/sub-agents) and [CLI reference](https://code.claude.com/docs/en/cli-reference). Array's fake checks establish the data flow through its runner and supervisor. They cannot establish all behavior of the installed binary.

`ClaudeAgentRunner` already asks Claude to forward child prose and uses its
existing observer hooks. `ClaudeEventTranslator` routes child frames with
`parent_tool_use_id`. `AgentSupervisor.adoptObservedChild` derives the record's
ID from the lead and spawning tool call, publishes a transcript chip and
attaches the child's events. The sidebar can open that record in a read-only
tile. Stop or a session crash interrupts observed children still working.
Part 1's native `stopIfIdle()` also refuses to reap a lead while child state
is active.

## Startup and limits

The lead's setup is already loaded when a light helper starts, so this path
avoids a second CLI startup and the second pass over session settings,
plugins and tools. Some model/tool setup per child still occurs. This worker
has a narrow allowlist by design. A separate helper that needs its own tools
still uses the regular launch. The lead's measurements found roughly one
second of startup associated with normal settings and tools, and a similar
124–140 MB idle footprint with or without them. The experiment leaves the
lead's existing settings and MCP configuration in place. It does not change
Claude's binary, account handling or provider authentication.

`--claude-light-helper-check` uses a fake CLI with a captured two-child
Claude stream, and verifies actual runner arguments, one process, observed
children, their parent chips, transcript and completion, and default and
Managed mode exclusions. The alternate baseline disables registration and
must fail to produce the two native records.

On the test Mac, an isolated replay against the native Claude 2.1.337 binary
held 42,621 bytes of tool history per child after three Read calls. Median
Claude footprint over three launches was 134 MB alone, 165 MB with one child,
247 MB with five and 237 MB with ten. All children were active when sampled.
The loopback replay saw child requests 32–132 ms after the lead received its
Agent calls, with no descendant processes in the repeat run. This measures a
bounded synthetic review and excludes Array, external inference and the local
replay server.
