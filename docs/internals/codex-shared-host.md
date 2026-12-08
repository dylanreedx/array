# Codex shared app-server review

Reviewed prototype `41ede58e1` against the stability preview. Array continues to
give each managed Codex agent its own app-server for a turn and its provider
descendants. The prototype's shared-host switch stays out of the product.

## Why the prototype is unsafe

| Requirement | Prototype behavior |
| --- | --- |
| Exit after the last agent is idle | `CodexSharedAppServerHost.release()` is empty. The static pool keeps the host, subscribers' thread fingerprints and resume parameters until explicit global teardown. Thirty completed agents can leave every acquired host resident. |
| Match all process-wide configuration | The pool hashes workspace scope, executable, arguments and environment. It launches with the first runner's working directory but omits that directory from the key. The supervisor groups by workspace, which can contain multiple projects and checkouts. A thread's later `cwd` alone can't account for process startup or project config loaded in the first checkout. `CODEX_HOME` is a path in the key, so changes to auth or config at the same path don't invalidate the process. |
| Keep model, sandbox and MCP settings private | The prototype removes the agent owner and workspace MCP from process launch and moves them into start/resume request overrides. Its own runner notes that a loaded Codex thread can ignore changed config on resume. The fingerprint covers cwd, thread overrides and workspace token. It omits model, sandbox and approval policy. The fake checks request JSON and cannot establish which settings the server actually applies to a loaded thread, its shells, hooks or MCP processes. |
| Stop one agent safely | The runner sends a scoped interrupt. If the server fails to acknowledge it or never confirms the turn and descendants ended, Array returns an error and unregisters the runner. The provider can still be running its work and the pool can accept further requests. Killing the process group at that point would stop every agent on that host. |
| Recover threads after a provider crash | The host notifies active runners of loss, starts a replacement, then replays retained `thread/resume` parameters. It keeps failed hosts in the static pool, so later acquisitions can keep failing until teardown. Recovery has no authenticated configuration generation for same-path changes and no atomic reconciliation between recovered threads and supervisor ownership. A shared failure also necessarily interrupts all turns in that host. A recovery contract needs to preserve each conversation and make every interrupted in-flight prompt's disposition explicit before it can be retried. |
| Route events and requests to one owner | The router mostly uses top-level `params.threadId` or `params.thread.id`. It discards other messages aside from account rate-limit updates. It aborts the whole process on conflicting ownership or pending-frame overflow. This leaves per-thread request routing and late terminal/usage delivery without the guarantees present in the dedicated transport lifecycle. |

The branch's mock used separate thread ids, fake recovery and stop acknowledgments.
It verified isolation on the wire in those cases. It also deliberately accepted a
host staying alive until `closeAll()` and an unconfirmed interrupt returning to
the caller while its turn might still run. Neither fits the shipping contract.

An offline probe with the prototype's host and transport kept its fake
app-server alive two seconds after the last runner released it. The production
supervisor's `--codex-process-isolation-check` drives dedicated hosts. It
checks working directories, stop and crash isolation, thread resume, and
process exit once each turn ends.

A new prototype needs a process identity tied to the executable, startup cwd,
resolved environment and config generation, plus explicit runtime confirmation
for thread-level settings that may differ. It needs reference-counted host
leases, a bounded and explicit outcome for unconfirmed stops, and thread
ownership and request routing scoped to a process generation. Keep the switch
off until those behaviors can be observed through the production supervisor
with fake CLIs and the installed server's actual config/interrupt semantics are
confirmed offline.
