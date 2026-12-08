# Array docs

## Using Array

Public documentation is served at `/docs/` on the website. The Markdown in
[`user/`](./user/) is the single source; Astro renders it directly.

- [Start here](./user/overview.md)
- [Install and connect](./user/install.md)
- [Everyday workflows](./user/workflows.md)
- [Navigation](./user/navigation.md)
- [Every tile](./user/tiles.md)
- [Boards and task handoff](./user/boards.md)
- [Settings and customization](./user/settings.md)
- [Managed agents](./user/agents.md)
- [CLI connections](./user/cli-connections.md)
- [Canvas tools and prompting](./user/canvas-tools.md)
- [Compaction](./user/compaction.md)
- [Storage](./user/storage.md)
- [Troubleshooting](./user/troubleshooting.md)
- [Companion (coming soon)](./user/companion.md)

Authoring and source verification: [Website documentation](./internals/public-documentation.md).

## Working on Array

Orientation and non-negotiables: [AGENTS.md](../AGENTS.md) (root). Policy-level
hard rules are the same file — `CLAUDE.md` symlinks to it.

- [Architecture overview](./internals/architecture-overview.md)
- [Agent providers (pi, claude, codex)](./internals/providers.md)
- [Claude light helpers experiment](./internals/claude-light-helpers.md)
- [Codex shared app-server review](./internals/codex-shared-host.md)
- [Managed orchestration gap status](./internals/managed-orchestration-gap-status.md) —
  host-text delivery, evidence limits and remaining contract consumers
- [QA: the matrix, self-checks, witnesses](./internals/qa.md)
- [Helper completion message attribution](./internals/helper-completion-attribution.md) —
  the 0.7.42/0.7.43 hotfixes, behavioral witnesses and historical-transcript limit
- [Subagent sidebar row identity](./internals/subagent-sidebar-row-identity.md) —
  compact helper styling when a scoped list omits its lead
- [Notification paths](./internals/notification-paths.md) — maintained trigger,
  policy, delivery and action map; all notification changes update this contract
- [macOS permissions](./internals/permissions.md) — every TCC permission Array
  can touch, when it asks, denial recovery, relaunch needs, and why programs in
  tiles are charged to Array
- [Tile selection and group transforms](./internals/tile-multiselect.md) — interaction
  contract, gesture ownership, performance and release verification
- Workspace API v1 (CX-01) — the frozen contracts are the header of
  `Sources/ContinuumRevivedCore/WorkspaceAPI/WorkspaceAPIContracts.swift`; the
  host service is `Sources/ContinuumRevived/App/WorkspaceAPIService.swift`; the
  pi bridge is `Sources/ContinuumRevivedCore/AgentProviders/PiHostToolBridge.swift`
  plus `Resources/PiExtensions/continuum-workspace-tools.ts`. Design and status:
  `.plans/59-parallel-product-investigations/canvas-awareness-api-design.md`.
- [Workspace permission scopes](./internals/workspace-permissions.md) — Free, Ask first, browser visits and session approvals.
- [Workspace iOS Preview control](./internals/workspace-ios-preview.md) — scoped
  device ownership, fresh images, acknowledged taps, human takeover and witnesses
- [Making an agent character set](./internals/agent-characters-authoring.md) — the
  theme file format, the states Array plays, the themes folder that reloads live,
  and the validator an agent runs
- [Performance on the canvas](./internals/performance.md) — the traps that froze
  the Markdown tile, and how to get evidence instead of theories
- [Performance budgets](./internals/performance-budgets.md) — deterministic work
  counters, synthetic stress scenarios, and real-gesture frame statistics
- [Scalability TDD](./internals/scalability-tdd.md) — regression ratchets,
  complexity witnesses, hardware validation, and the staged canvas/agent plan
- [Infinite-canvas rendering research](./internals/infinite-canvas-rendering-research.md)
  — transferable Figma/game/map/Apple techniques and the AppKit-to-hybrid
  escalation ladder

### Runbooks

- [Release](../RELEASE.md) (repo root)
- [Versioning + release ledger](./VERSIONING.md)

### Program history

- [`38-tickets/`](./38-tickets/) — the ticket/program system every change is
  developed under. Stable paths (code comments cite them); the go-live program
  record is [`38-tickets/95-go-live.md`](./38-tickets/95-go-live.md).

### Forward plans

- [`.plans/`](../.plans/) — numbered plans for work that is designed but not
  started.

- [Collaboration implementation](internals/collaboration.md) — [research, plan and progress](../.plans/105-collaboration/README.md).
