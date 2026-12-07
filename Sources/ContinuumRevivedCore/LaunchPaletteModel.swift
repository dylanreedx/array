import Foundation

public enum LaunchPaletteAction: Equatable, Sendable {
    case newManagedAgent
    /// An agent with no tile at all (P2A.6): it runs, persists and appears in the
    /// supervisor's records without any canvas layout.
    case newHeadlessAgent
    /// P2D.6 — one agent per selected row of the focused ticket-queue tile, each
    /// in its own worktree.
    case fanOutQueueSelection
    case newNote
    case newBoard
    case openBoard
    case newBrowser
    case newIOSPreview
    case openFile
    case openFileTree
    case newDiffReview
    /// Share by link (`.plans/105-collaboration`, round 2): the selected tiles
    /// when there are some, otherwise the Share tool's marquee.
    case shareArea
    case fitCanvasToAll
    case tidyCanvas
    /// Reveal the already-current tile for work — the searchable twin of
    /// hold-⌥ Return. Same helper, same framing; this row exists so the action
    /// is discoverable without knowing the chord.
    case focusCurrentTile
    case previousView
    case previousTile
    case previousZone
    case toggleWorkspaceSidebar
    /// 0.7.30 — the top bar's process menu: what agents left running, and ports.
    case showProcesses
    case openURL(String)
    case switchProject(UUID)
    case addProjectToCanvas(UUID)
    /// Register a folder that is not a project yet, and place it on this canvas.
    /// M1.11 (`.plans/46`) — distinct from `addProjectToCanvas`, which needs an id
    /// that does not exist yet. It is the only add route a workspace with no
    /// projects has.
    case addProject
    case newWorkspace
    case renameWorkspace(UUID)
    case deleteWorkspace(UUID)
    case switchWorkspace(UUID)
    case openInspectorForFocusedBrowser
    /// Show the focused note's or file's backing file in Finder. Contextual:
    /// offered only while the focused tile has a file on disk.
    case revealFocusedTileInFinder
    case spawnHarnessRole(HarnessRole)
    case jumpToTile(UUID)
    case jumpToZone(UUID)
    case createZone
    case renameCurrentZone
    case pickCurrentZoneColor
    case changeCurrentZoneScope
    case toggleCurrentZoneAutoLayout
    case tidyCurrentZone
    case replayGettingStarted
    /// Offered only while a newer version exists and Array may run its update.
    case updateAgentCLI(AgentHarness)
    case checkAgentCLIUpdates

    public var displayName: String {
        switch self {
        case .newManagedAgent:
            return "New Agent…"
        case .newHeadlessAgent:
            return "New Agent Without a Tile…"
        case .fanOutQueueSelection:
            return "Fan Out Selected Tickets…"
        case .newNote:
            return "New Note"
        case .openBoard:
            return "Open Board…"
        case .newBoard:
            return "New Board"
        case .newBrowser:
            return "New Browser"
        case .newIOSPreview:
            return "New iOS Preview"
        case .openFile:
            return "Open File..."
        case .openFileTree:
            return "Open File Tree..."
        case .newDiffReview:
            return "New Diff Review"
        case .shareArea:
            return "Share…"
        case .fitCanvasToAll:
            return "Fit Canvas to All"
        case .tidyCanvas:
            return "Tidy Canvas"
        case .focusCurrentTile:
            return "Focus Current Tile"
        case .previousView:
            return "Back to Previous View"
        case .previousTile:
            return "Go to Previous Tile"
        case .previousZone:
            return "Go to Previous Zone"
        case .toggleWorkspaceSidebar:
            return "Toggle Workspace Sidebar"
        case .showProcesses:
            return "Show Processes"
        case let .openURL(url):
            return "Open \"\(url)\"…"
        case .switchProject:
            return "Switch Project…"
        case .addProjectToCanvas:
            return "Add Project to Canvas…"
        case .addProject:
            return "Add Project…"
        case .newWorkspace:
            return "New Workspace…"
        case .renameWorkspace:
            return "Rename Workspace…"
        case .deleteWorkspace:
            return "Delete Workspace…"
        case .switchWorkspace:
            return "Switch Workspace…"
        case .openInspectorForFocusedBrowser:
            return "Open Inspector for Focused Browser"
        case .revealFocusedTileInFinder:
            return "Reveal in Finder"
        case let .spawnHarnessRole(role):
            return "Run \(role.displayName) Agent…"
        case .jumpToTile:
            return "Jump to Tile…"
        case .jumpToZone:
            return "Jump to Zone…"
        case .createZone:
            return "Create Zone…"
        case .renameCurrentZone: return "Rename This Zone…"
        case .pickCurrentZoneColor: return "Color This Zone…"
        case .changeCurrentZoneScope: return "Change This Zone Project/Home…"
        case .toggleCurrentZoneAutoLayout: return "Toggle This Zone Auto Layout"
        case .tidyCurrentZone: return "Tidy This Zone"
        case .replayGettingStarted: return "Replay Getting Started"
        case let .updateAgentCLI(harness): return "Update \(harness.rawValue)"
        case .checkAgentCLIUpdates: return "Check for CLI Updates"
        }
    }

    fileprivate var filterTokens: [String] {
        switch self {
        case .newManagedAgent:
            return ["new", "agent", "managed", "assistant"]
        case .newHeadlessAgent:
            return ["new", "agent", "headless", "tileless"]
        case .fanOutQueueSelection:
            return ["fan", "out", "fanout", "agents", "tickets", "queue", "selected", "batch"]
        case .newNote:
            return ["new", "note"]
        case .openBoard:
            return ["open", "board", "saved", "closed", "reopen", "kanban"]
        case .newBoard:
            return ["new", "board", "kanban", "tasks", "cards"]
        case .newBrowser:
            return ["new", "browser", "web"]
        case .newIOSPreview:
            return ["new", "ios", "preview", "simulator", "iphone", "ipad", "device"]
        case .openFile:
            return ["open", "file"]
        case .openFileTree:
            return ["open", "file", "tree"]
        case .newDiffReview:
            return ["new", "diff", "review", "git"]
        case .shareArea:
            return ["share", "link", "invite", "collaborate", "area", "selection"]
        case .fitCanvasToAll:
            return ["fit", "zoom", "all", "canvas"]
        case .tidyCanvas:
            return ["tidy", "arrange", "layout", "canvas", "jelly"]
        case .focusCurrentTile:
            return ["focus", "current", "tile", "reveal", "work", "activate"]
        case .previousView:
            return ["back", "previous", "view", "camera"]
        case .previousTile:
            return ["go", "previous", "tile", "back"]
        case .previousZone:
            return ["go", "previous", "zone", "back"]
        case .toggleWorkspaceSidebar:
            return ["toggle", "show", "hide", "workspace", "sidebar", "view"]
        case .showProcesses:
            return ["processes", "ports", "running", "background", "jobs", "dev", "server", "localhost"]
        case .openURL:
            return ["open", "url", "browser", "web"]
        case .switchProject:
            return ["switch", "project"]
        case .addProjectToCanvas:
            return ["add", "project", "canvas", "zone"]
        case .addProject:
            // Deliberately no "new" or "open": "Add Project…" is not one of the
            // New-something actions, and padding it into those queries makes the
            // list noisier for no benefit. `--palette-checks` pins both.
            return ["add", "project", "register", "folder"]
        case .newWorkspace:
            return ["new", "workspace", "canvas"]
        case .renameWorkspace:
            return ["rename", "workspace", "canvas"]
        case .deleteWorkspace:
            return ["delete", "workspace", "canvas"]
        case .switchWorkspace:
            return ["switch", "workspace", "canvas"]
        case .openInspectorForFocusedBrowser:
            return ["open", "inspector", "focused", "browser", "continuum", "tile"]
        case .revealFocusedTileInFinder:
            return ["reveal", "show", "finder", "file", "folder", "note"]
        case let .spawnHarnessRole(role):
            return ["run", "spawn", "agent", "harness", "role", role.id, role.displayName.lowercased()]
        case .jumpToTile:
            return ["jump", "tile", "go"]
        case .jumpToZone:
            return ["jump", "zone", "go"]
        case .createZone:
            return ["create", "new", "zone"]
        case .renameCurrentZone: return ["this", "zone", "rename", "name"]
        case .pickCurrentZoneColor: return ["this", "zone", "color", "colour", "palette"]
        case .changeCurrentZoneScope: return ["this", "zone", "project", "home", "scope", "directory"]
        case .toggleCurrentZoneAutoLayout: return ["this", "zone", "auto", "layout", "toggle"]
        case .tidyCurrentZone: return ["this", "zone", "tidy", "arrange", "layout"]
        case .replayGettingStarted: return ["replay", "getting", "started", "onboarding", "learn", "tutorial"]
        case let .updateAgentCLI(harness): return ["update", "upgrade", "cli", "version", harness.rawValue.lowercased()]
        case .checkAgentCLIUpdates: return ["check", "cli", "updates", "update", "upgrade", "version", "claude", "codex", "gemini", "pi"]
        }
    }
}

public enum CommandCenterAttentionReason: String, Equatable, Sendable {
    case approval
    case input

    public var displayName: String {
        switch self {
        case .approval: return "Approval requested"
        case .input: return "Waiting for your input"
        }
    }
}

/// A navigable tile plus the optional presentation facts already owned by the
/// app. The id/title-only initializer remains source-compatible for older
/// callers and checks; command-center copy never has to infer agent identity
/// from a title such as "Jump to GPT 5.6".
public struct JumpTileRow: Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let kind: TileKind?
    public let contextTitle: String?
    public let modelID: String?
    public let modelDisplayName: String?
    public let statusLabel: String?
    public let attentionReason: CommandCenterAttentionReason?

    public init(
        id: UUID,
        title: String,
        kind: TileKind? = nil,
        contextTitle: String? = nil,
        modelID: String? = nil,
        modelDisplayName: String? = nil,
        statusLabel: String? = nil,
        attentionReason: CommandCenterAttentionReason? = nil
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.contextTitle = contextTitle
        self.modelID = modelID
        self.modelDisplayName = modelDisplayName
        self.statusLabel = statusLabel
        self.attentionReason = attentionReason
    }
}

public struct JumpZoneRow: Equatable, Sendable {
    public let id: UUID
    public let title: String

    public init(id: UUID, title: String) {
        self.id = id
        self.title = title
    }
}

public struct LaunchPaletteProfileRow: Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let detail: String
    public let isSelectable: Bool

    public init(id: String, displayName: String, detail: String, isSelectable: Bool) {
        self.id = id
        self.displayName = displayName
        self.detail = detail
        self.isSelectable = isSelectable
    }
}

/// One exact, fully-qualified managed-agent model offered by the command
/// center's shallow New Agent configuration step.
public struct AgentModelPaletteRow: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case catalog
        case configuredDefault
        case recentlyUsed
    }

    public let id: String
    public let displayName: String
    public let providerName: String
    public let kind: Kind
    /// The CLI that offered this id and will run it. Ids collide across
    /// harnesses (`openai-codex/gpt-5.6-luna` is Codex's and Pi's), so the
    /// choice is the PAIR; nil only for rows a check built without one.
    public let harness: AgentHarness?

    public init(id: String, displayName: String, providerName: String, kind: Kind = .catalog, harness: AgentHarness? = nil) {
        self.id = id
        self.displayName = displayName
        self.providerName = providerName
        self.kind = kind
        self.harness = harness
    }
}

/// One "New <Harness> Agent…" row: a tile-bound agent on a NAMED CLI. Offered
/// for every harness, whatever Settings seeds; a harness that is not ready is
/// still listed, unselectable, saying why (CLAUDE.md #3: the CLI's own login,
/// never a key). Selecting one never falls back to another CLI.
public struct AgentHarnessPaletteRow: Equatable, Sendable {
    public let harness: AgentHarness
    /// The harness Settings seeds new agents with.
    public let isDefault: Bool
    /// Why this harness cannot start an agent now; nil when it can.
    public let unavailableReason: String?

    public init(harness: AgentHarness, isDefault: Bool, unavailableReason: String? = nil) {
        self.harness = harness
        self.isDefault = isDefault
        self.unavailableReason = unavailableReason
    }

    public var isSelectable: Bool { unavailableReason == nil }

    /// Stable dispatch/recents identity: `action:new-agent:claude-code` etc.
    public var stableID: String { "action:new-agent:\(Self.slug(harness))" }

    public static func slug(_ harness: AgentHarness) -> String {
        switch harness {
        case .claudeCode: return "claude-code"
        case .codex: return "codex"
        case .gemini: return "gemini"
        case .pi: return "pi"
        }
    }

    public var keywords: [String] {
        switch harness {
        case .claudeCode: return ["claude", "code", "anthropic"]
        case .codex: return ["codex", "openai", "gpt"]
        case .gemini: return ["gemini", "google"]
        case .pi: return ["pi"]
        }
    }
}

/// An agent with NO canvas tile, offered so it can still be reached.
///
/// `jumpToTile` is built from tiles on the canvas, so it cannot represent any of
/// these — and "closed" is not the only tile-less lifecycle. An agent is also
/// tile-less while headless (never given a tile), snoozed, or settled;
/// `AgentInventory` unions "tiled or headless" records, and the record's
/// `displayName` deliberately survives its tile because the AGENT is the entity.
/// Keyed by agent id for that reason: there is no tile id to key on.
///
/// This row is the only way to reach any of them once the workspace sidebar's
/// agent inbox is gone (.plans/10-command-center-absorbs-sidebar.md).
public struct TilelessAgentPaletteRow: Equatable, Sendable {
    public let agentId: UUID
    public let displayName: String
    /// Model display name or provider id — the same metadata the inbox row
    /// shows, searchable without becoming part of the command identity.
    public let detail: String?
    /// Closed (archived) rather than merely tile-less. Decides History vs the
    /// live categories. Asked of `InboxLifecycle.isArchived` at the call site:
    /// the sidebar's History section also holds SETTLED agents (decisions pass),
    /// which the command center keeps offering as live agents to open.
    public let isClosed: Bool
    /// Deleted: choosing the row restores the agent. Listed with History.
    public let isDeleted: Bool
    /// Live status word, when the agent has a turn snapshot.
    public let statusLabel: String?
    /// Set when the agent is blocked on the user; promotes the row to Needs You
    /// exactly as it does for a tiled agent.
    public let attentionReason: CommandCenterAttentionReason?

    public init(
        agentId: UUID,
        displayName: String,
        detail: String? = nil,
        isClosed: Bool = false,
        isDeleted: Bool = false,
        statusLabel: String? = nil,
        attentionReason: CommandCenterAttentionReason? = nil
    ) {
        self.agentId = agentId
        self.displayName = displayName
        self.detail = detail
        self.isClosed = isClosed
        self.isDeleted = isDeleted
        self.statusLabel = statusLabel
        self.attentionReason = attentionReason
    }
}

public enum LaunchPaletteRow: Equatable, Sendable {
    case profile(LaunchPaletteProfileRow)
    case agentModel(AgentModelPaletteRow)
    case agentHarness(AgentHarnessPaletteRow)
    case tilelessAgent(TilelessAgentPaletteRow)
    case action(LaunchPaletteAction)
    case project(ProjectPickerRow)
    case workspace(WorkspaceEntry)
    case workspaceAction(LaunchPaletteAction, WorkspaceEntry)
    case jumpToTile(JumpTileRow)
    case jumpToZone(JumpZoneRow)

    public var displayName: String {
        switch self {
        case let .profile(profile): return profile.displayName
        case let .agentModel(model): return model.displayName
        case let .agentHarness(row): return "New \(row.harness.rawValue) Agent…"
        case let .action(action): return action.displayName
        case let .project(project):
            if project.worktreeOf != nil {
                return "Add \(project.name) Worktree to Canvas"
            }
            return "Add \(project.name) to Canvas"
        case let .workspace(workspace): return "Switch to \(workspace.name) Workspace"
        case let .workspaceAction(action, workspace):
            switch action {
            case .renameWorkspace: return "Rename \(workspace.name) Workspace…"
            case .deleteWorkspace: return "Delete \(workspace.name) Workspace…"
            default: return action.displayName
            }
        case let .jumpToTile(tile): return "Jump to \(tile.title)"
        case let .jumpToZone(zone): return "Jump to \(zone.title)"
        case let .tilelessAgent(agent):
            if agent.isDeleted { return "Restore \(agent.displayName)" }
            return agent.isClosed ? "Reopen \(agent.displayName)" : "Open \(agent.displayName)"
        }
    }

    /// The fully-qualified `provider/model` id when this row IS a model choice.
    /// Lets the surface group model rows by provider without reaching into the
    /// associated value at the call site.
    public var agentModelID: String? {
        if case let .agentModel(model) = self { return model.id }
        return nil
    }

    public var isSelectable: Bool {
        switch self {
        case let .profile(profile): return profile.isSelectable
        case .agentModel: return true
        case let .agentHarness(row): return row.isSelectable
        case .tilelessAgent: return true
        case .action: return true
        case let .project(project): return project.isSelectable
        case let .workspace(workspace): return !workspace.projectIds.isEmpty
        case .workspaceAction: return true
        case .jumpToTile: return true
        case .jumpToZone: return true
        }
    }

    fileprivate func matches(query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return matcher.matches(CommandCenterSearchQuery(query))
    }

    /// The row's own vocabulary, lowercased once. `matches(query:)` and the
    /// command center's search index both read it, so there is one definition
    /// of what a row matches.
    var matcher: CommandCenterRowMatcher {
        func lower(_ values: [String]) -> [String] { values.map { $0.lowercased() } }
        switch self {
        case let .profile(profile):
            return CommandCenterRowMatcher(wholeQuery: lower([profile.displayName, profile.id]))
        case let .agentModel(model):
            return CommandCenterRowMatcher(allTokens: lower([model.displayName, model.id, model.providerName, "agent model provider"]))
        case let .agentHarness(row):
            return CommandCenterRowMatcher(allTokens: lower(["new agent managed", row.harness.rawValue] + row.keywords))
        case let .tilelessAgent(agent):
            // Section vocabulary as well as the agent's own name, so the block is
            // findable without remembering what the agent was called.
            let vocabulary = agent.isDeleted
                ? "history deleted restore recover agent"
                : agent.isClosed ? "history closed reopen agent" : "agent open headless no tile"
            return CommandCenterRowMatcher(allTokens: lower([
                agent.displayName, agent.detail ?? "", agent.statusLabel ?? "",
                agent.attentionReason?.displayName ?? "", vocabulary,
            ]))
        case let .action(action):
            return CommandCenterRowMatcher(
                displayName: action.displayName.lowercased(),
                filterTokens: action.filterTokens,
                requiresBackWord: action == .previousView || action == .previousTile || action == .previousZone)
        case let .project(project):
            var haystacks = ["add project canvas zone", "switch project", project.name, project.rootPath, project.id.uuidString]
            if let worktreeOf = project.worktreeOf {
                haystacks += ["worktree", worktreeOf.uuidString]
            }
            return CommandCenterRowMatcher(allTokens: lower(haystacks))
        case let .workspace(workspace):
            return CommandCenterRowMatcher(allTokens: lower(["switch workspace canvas", workspace.name, workspace.id.uuidString]))
        case let .workspaceAction(action, workspace):
            return CommandCenterRowMatcher(allTokens: lower([action.displayName, workspace.name, workspace.id.uuidString]))
        case let .jumpToTile(tile):
            return CommandCenterRowMatcher(allTokens: lower(["jump tile go", tile.title, tile.id.uuidString]))
        case let .jumpToZone(zone):
            return CommandCenterRowMatcher(allTokens: lower(["jump zone go", zone.title, zone.id.uuidString]))
        }
    }
}

/// Lowercased text searched as UTF-8 bytes with `memmem`: one C call per
/// token instead of a Foundation `String.contains` per haystack, which on a
/// big workspace was most of a keystroke.
struct CommandCenterSearchText: Sendable {
    let bytes: [UInt8]

    /// Haystacks joined by a newline, which no query token can contain, so
    /// "the joined text contains the token" means "some haystack does".
    init(_ haystacks: [String]) {
        bytes = Array(haystacks.joined(separator: "\n").precomposedStringWithCanonicalMapping.utf8)
    }

    func contains(_ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty else { return true }
        guard needle.count <= bytes.count else { return false }
        return bytes.withUnsafeBytes { haystack in
            needle.withUnsafeBytes { needle in
                memmem(haystack.baseAddress, haystack.count, needle.baseAddress, needle.count) != nil
            }
        }
    }
}

/// A lowercased query, split once per keystroke.
struct CommandCenterSearchQuery {
    let whole: [UInt8]
    let tokens: [[UInt8]]
    let words: [String]

    init(_ lowercasedQuery: String) {
        let canonical = lowercasedQuery.precomposedStringWithCanonicalMapping
        whole = Array(canonical.utf8)
        words = canonical.split(separator: " ").map(String.init)
        tokens = words.map { Array($0.utf8) }
    }
}

/// How one row matches a lowercased query. Precomputed per palette open by
/// `CommandCenterSearchIndex`, so a keystroke never lowercases a title.
struct CommandCenterRowMatcher: Sendable {
    enum Kind: Sendable {
        /// Any haystack contains the whole query (launch profiles).
        case wholeQuery
        /// Every query token is contained in some haystack.
        case allTokens
        /// The display name contains the query, or every query token and some
        /// filter token contain one another.
        case action(filterTokens: [[UInt8]], requiresBackWord: Bool)
    }

    let kind: Kind
    let text: CommandCenterSearchText

    init(wholeQuery haystacks: [String]) { kind = .wholeQuery; text = CommandCenterSearchText(haystacks) }
    init(allTokens haystacks: [String]) { kind = .allTokens; text = CommandCenterSearchText(haystacks) }
    init(displayName: String, filterTokens: [String], requiresBackWord: Bool) {
        kind = .action(filterTokens: filterTokens.map { Array($0.precomposedStringWithCanonicalMapping.utf8) },
                       requiresBackWord: requiresBackWord)
        text = CommandCenterSearchText([displayName])
    }

    func matches(_ query: CommandCenterSearchQuery) -> Bool {
        switch kind {
        case .wholeQuery:
            return text.contains(query.whole)
        case .allTokens:
            return query.tokens.allSatisfy(text.contains)
        case let .action(filterTokens, requiresBackWord):
            if requiresBackWord {
                guard query.words.contains(where: { ["previous", "prev", "back"].contains($0) }) else { return false }
            }
            if text.contains(query.whole) { return true }
            return query.tokens.allSatisfy { queryToken in
                let typed = CommandCenterSearchText(bytes: queryToken)
                return filterTokens.contains { token in
                    typed.contains(token) || CommandCenterSearchText(bytes: token).contains(queryToken)
                }
            }
        }
    }
}

extension CommandCenterSearchText {
    init(bytes: [UInt8]) { self.bytes = bytes }

    func hasPrefix(_ prefix: [UInt8]) -> Bool {
        guard prefix.count <= bytes.count else { return false }
        return bytes.withUnsafeBytes { text in
            prefix.withUnsafeBytes { prefix in memcmp(text.baseAddress, prefix.baseAddress, prefix.count) == 0 }
        }
    }
}

public enum CommandCenterCategory: String, CaseIterable, Equatable, Sendable {
    case needsYou = "Needs You"
    case recent = "Recent"
    case agentsAndTiles = "Agents & Tiles"
    case workspacesAndProjects = "Workspaces & Projects"
    case actions = "Actions"
    case create = "Create"
    case models = "Choose Model"
    case developer = "Developer"
    /// LAST, deliberately: closed agents are the only rows you go looking for,
    /// so they may never displace one you did not ask for. Same reasoning as the
    /// inbox's collapsed-by-default History header (.plans/05-close-to-history.md).
    case history = "History"
}

/// Product-facing command-center copy and policy. `row` remains the stable
/// dispatch identity; the AppKit surface never has to derive language from an
/// enum case or reverse-map a cleaned-up title.
public struct CommandCenterItem: Equatable, Sendable {
    public let row: LaunchPaletteRow
    public let category: CommandCenterCategory
    public let title: String
    public let subtitle: String?
    public let iconSystemName: String
    public let aliases: [String]
    public let isDefaultVisible: Bool
    public let isSafeRecent: Bool
    public let stableID: String

    public init(
        row: LaunchPaletteRow,
        category: CommandCenterCategory,
        title: String,
        subtitle: String? = nil,
        iconSystemName: String,
        aliases: [String] = [],
        isDefaultVisible: Bool,
        isSafeRecent: Bool,
        stableID: String
    ) {
        self.row = row
        self.category = category
        self.title = title
        self.subtitle = subtitle
        self.iconSystemName = iconSystemName
        self.aliases = aliases
        self.isDefaultVisible = isDefaultVisible
        self.isSafeRecent = isSafeRecent
        self.stableID = stableID
    }
}

public struct CommandCenterSection: Equatable, Sendable {
    public let category: CommandCenterCategory
    public let items: [CommandCenterItem]

    public init(category: CommandCenterCategory, items: [CommandCenterItem]) {
        self.category = category
        self.items = items
    }
}

public enum LaunchPaletteModel {
    public static let defaultItemLimit = 12
    public static let recentItemLimit = 5

    /// `agentHarnesses` are inserted straight after the plain New Agent row, in
    /// the order given (the caller puts the default harness first).
    public static func makeRows(profiles: [LaunchPaletteProfileRow], projects: [ProjectPickerRow] = [], workspaces: [WorkspaceEntry] = [], contextualActions: [LaunchPaletteAction] = [], harnessRoles: [HarnessRole] = [], jumpTiles: [JumpTileRow] = [], jumpZones: [JumpZoneRow] = [], tilelessAgents: [TilelessAgentPaletteRow] = [], agentHarnesses: [AgentHarnessPaletteRow] = []) -> [LaunchPaletteRow] {
        var actionRows = CommandRegistry.paletteActions().map(LaunchPaletteRow.action)
        if !agentHarnesses.isEmpty {
            let index = actionRows.firstIndex(of: .action(.newManagedAgent)).map { $0 + 1 } ?? 0
            actionRows.insert(contentsOf: agentHarnesses.map(LaunchPaletteRow.agentHarness), at: index)
        }
        return profiles.map(LaunchPaletteRow.profile)
            + actionRows
            + contextualActions.map(LaunchPaletteRow.action)
            + harnessRoles.map { LaunchPaletteRow.action(.spawnHarnessRole($0)) }
            + jumpTiles.map(LaunchPaletteRow.jumpToTile)
            + jumpZones.map(LaunchPaletteRow.jumpToZone)
            + [LaunchPaletteRow.action(.createZone)]
            + workspaces.flatMap { workspace in
            [
                LaunchPaletteRow.workspace(workspace),
                LaunchPaletteRow.workspaceAction(.renameWorkspace(workspace.id), workspace),
                LaunchPaletteRow.workspaceAction(.deleteWorkspace(workspace.id), workspace)
            ]
        } + projects.map(LaunchPaletteRow.project)
            + tilelessAgents.map(LaunchPaletteRow.tilelessAgent)
    }

    public static func filterRows(_ rows: [LaunchPaletteRow], query: String) -> [LaunchPaletteRow] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.lowercased()
        let filtered = rows.filter { $0.matches(query: normalized) }
        if let candidate = urlCandidate(from: trimmed) {
            return [.action(.openURL(candidate))] + filtered
        }
        return filtered
    }

    public static func makeSections(
        rows: [LaunchPaletteRow],
        query: String,
        recentIDs: [String] = []
    ) -> [CommandCenterSection] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return makeSections(index: CommandCenterSearchIndex(rows: rows), query: trimmed)
        }

        // The empty-query home is a launch surface, not an availability report.
        // Missing profiles remain searchable (with their explanation), but they
        // must never consume one of the twelve recognition-first home slots.
        let allItems = rows.filter(\.isSelectable).map(presentation(for:))
        let byID = allItems.reduce(into: [String: CommandCenterItem]()) { result, item in
            if result[item.stableID] == nil { result[item.stableID] = item }
        }
        let needsYouItems = Array(allItems.filter { $0.category == .needsYou }.prefix(defaultItemLimit))
        let needsYouIDs = Set(needsYouItems.map(\.stableID))
        // Keep the actions that establish Array's basic workflow visible in
        // a stable order. A terminal is a dynamic launch profile, so find it by
        // its product-facing title rather than assuming a profile id.
        // Plain New Agent is the default CLI's; every other CLI that can run
        // follows it, so starting a non-default agent never needs a search.
        // Those rows ride on top of the twelve slots rather than evicting the
        // categories below them.
        let otherHarnessIDs = allItems.compactMap { item -> String? in
            guard case let .agentHarness(harness) = item.row, !harness.isDefault else { return nil }
            return item.stableID
        }
        let homeLimit = defaultItemLimit + otherHarnessIDs.count
        let pinnedStableIDs = ["action:new-agent"] + otherHarnessIDs + [
            allItems.first(where: { item in
                if case .profile = item.row { return item.title == "Terminal" }
                return false
            })?.stableID,
            "action:new-browser",
            "action:open-file",
            "action:new-note",
            "action:create-zone",
        ].compactMap { $0 }
        let pinnedItems = Array(pinnedStableIDs.compactMap { byID[$0] }
            .filter { !needsYouIDs.contains($0.stableID) }
            .prefix(max(0, homeLimit - needsYouItems.count)))
        let pinnedIDs = Set(pinnedItems.map(\.stableID))

        let recentItems = Array(sanitizeRecentIDs(recentIDs, rows: rows)
            .compactMap { byID[$0] }
            .filter { !needsYouIDs.contains($0.stableID) && !pinnedIDs.contains($0.stableID) }
            .prefix(max(0, homeLimit - needsYouItems.count - pinnedItems.count)))
        var remaining = max(0, homeLimit - needsYouItems.count - pinnedItems.count - recentItems.count)
        var homeItems: [CommandCenterItem] = []
        for category in [CommandCenterCategory.create, .models, .workspacesAndProjects, .actions] {
            let candidates = allItems.filter {
                let candidate = $0
                return candidate.category == category
                    && candidate.isDefaultVisible
                    && !pinnedIDs.contains(candidate.stableID)
                    && !recentItems.contains(where: { $0.stableID == candidate.stableID })
            }
            let slice = Array(candidates.prefix(remaining))
            homeItems.append(contentsOf: slice)
            remaining -= slice.count
            if remaining == 0 { break }
        }

        var result: [CommandCenterSection] = []
        if !needsYouItems.isEmpty { result.append(CommandCenterSection(category: .needsYou, items: needsYouItems)) }
        if !recentItems.isEmpty { result.append(CommandCenterSection(category: .recent, items: recentItems)) }
        result.append(contentsOf: sections(from: pinnedItems + homeItems, order: [.create, .models, .workspacesAndProjects, .actions]))
        return result
    }

    /// Typed search over an index built once per palette open: a single pass
    /// over precomputed, lowercased vocabulary, ranked by create-vs-find intent.
    /// `lastPicks` maps a normalized query to the stable id he last committed
    /// for exactly that query; that row leads when it is still offered.
    public static func makeSections(
        index: CommandCenterSearchIndex,
        query: String,
        lastPicks: [String: String] = [:],
        narrowing: CommandCenterSearchNarrowing? = nil
    ) -> [CommandCenterSection] {
        rankedSections(from: searchItems(index: index, query: query, lastPicks: lastPicks, narrowing: narrowing))
    }

    public static func searchItems(
        index: CommandCenterSearchIndex,
        query: String,
        lastPicks: [String: String] = [:],
        narrowing: CommandCenterSearchNarrowing? = nil
    ) -> [CommandCenterItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = normalizedPickQuery(trimmed)
        guard !normalized.isEmpty else { return [] }
        let typed = CommandCenterSearchQuery(normalized)
        let intent = CommandCenterIntent.read(normalized, query: typed, index: index)
        let createTarget = intent.createStableID
        let remainder = intent.remainder.map(CommandCenterSearchQuery.init)
        let rankQuery = remainder ?? typed
        let rankBytes = rankQuery.whole
        let learned = lastPicks[normalized]

        // Plain integers only: sorting a thousand first-keystroke matches must
        // not copy entries or compare strings.
        struct Scored {
            let preferredTitle: Bool
            let boost: Int
            let match: Int
            let categoryRank: Int
            let harnessOrder: Int
            let titleOrder: Int
            let position: Int
        }
        let targetPosition = createTarget.flatMap { index.positionByStableID[$0] } ?? -1
        let learnedPosition = learned.flatMap { index.positionByStableID[$0] } ?? -1
        let urlEntry = urlCandidate(from: trimmed).map { CommandCenterSearchIndex.Entry(row: .action(.openURL($0))) }
        func entry(at position: Int) -> CommandCenterSearchIndex.Entry {
            position < 0 ? urlEntry! : index.entries[position]
        }
        func score(_ entry: CommandCenterSearchIndex.Entry, position: Int, titleOrder: Int) -> Scored {
            let boost = position >= 0 && position == learnedPosition ? 0 : (position >= 0 && position == targetPosition ? 1 : 2)
            let title = entry.titleText
            let preferredTitle: Bool
            switch intent.titlePriority {
            case .none:
                preferredTitle = false
            case .typed:
                preferredTitle = title.hasPrefix(rankBytes) && entry.item.row.isSelectable
            case .openDestination:
                preferredTitle = entry.specificTitle?.contains(rankBytes) == true
            }
            let match: Int
            // The navigation shortcut searches for zones. Existing destinations
            // precede creation even when only the Zone alias matches their name.
            if normalized == "zone", case .jumpToZone = entry.item.row { match = -1 }
            else if title.bytes == rankBytes { match = 0 }
            else if title.hasPrefix(rankBytes) { match = 1 }
            else if title.contains(rankBytes) { match = 2 }
            // Word-aware fuzzy: query words that start the title's words beat
            // scattered typos, and both beat a hit that is only in the
            // subtitle or an alias ("ope" inside "scope").
            else { match = entry.fuzzyTier(rankQuery) ?? 6 }
            return Scored(preferredTitle: preferredTitle, boost: boost, match: match, categoryRank: entry.categoryRank,
                          harnessOrder: entry.harnessOrder ?? -1, titleOrder: titleOrder, position: position)
        }

        var scored: [Scored] = []
        if let urlEntry {
            scored.append(score(urlEntry, position: -1, titleOrder: index.titleOrder(for: urlEntry.lowerTitle)))
        }
        var included = [Bool](repeating: false, count: index.entries.count)
        let scratch = narrowing ?? CommandCenterSearchNarrowing()
        for position in index.matchingPositions(typed, cache: &scratch.typed) { included[position] = true }
        if let remainder {
            for position in index.matchingPositions(remainder, cache: &scratch.remainder) { included[position] = true }
        }
        if targetPosition >= 0 { included[targetPosition] = true }
        for position in index.entries.indices where included[position] {
            scored.append(score(index.entries[position], position: position, titleOrder: index.titleOrders[position]))
        }
        scored.sort { lhs, rhs in
            if lhs.preferredTitle != rhs.preferredTitle { return lhs.preferredTitle }
            if lhs.boost != rhs.boost { return lhs.boost < rhs.boost }
            if lhs.match != rhs.match { return lhs.match < rhs.match }
            if lhs.categoryRank != rhs.categoryRank { return lhs.categoryRank < rhs.categoryRank }
            // New <Harness> Agent rows keep their given order — the Settings
            // default first — rather than falling to alphabetical.
            if lhs.harnessOrder >= 0, rhs.harnessOrder >= 0, lhs.harnessOrder != rhs.harnessOrder { return lhs.harnessOrder < rhs.harnessOrder }
            if lhs.titleOrder != rhs.titleOrder { return lhs.titleOrder < rhs.titleOrder }
            return lhs.position < rhs.position
        }
        return scored.map { scored in
            let item = entry(at: scored.position).item
            // The creation row says what Return will do: "New Terminal", not a
            // second "Terminal" beside the one already on the canvas.
            guard item.stableID == createTarget, !item.title.lowercased().hasPrefix("new ") else { return item }
            return CommandCenterItem(
                row: item.row, category: item.category, title: "New \(item.title)", subtitle: item.subtitle,
                iconSystemName: item.iconSystemName, aliases: item.aliases, isDefaultVisible: item.isDefaultVisible,
                isSafeRecent: item.isSafeRecent, stableID: item.stableID)
        }
    }

    /// Lowercased, trimmed, single-spaced: the key a last pick is stored under.
    public static func normalizedPickQuery(_ query: String) -> String {
        query.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    public static let lastPickLimit = 64
    private static let lastPickSeparator = "\u{1F}"

    /// `entries` is most-recent-first "query␟stableID" strings (plist-safe).
    public static func lastPicks(from entries: [String]) -> [String: String] {
        entries.reversed().reduce(into: [String: String]()) { result, entry in
            let parts = entry.components(separatedBy: lastPickSeparator)
            if parts.count == 2, !parts[0].isEmpty { result[parts[0]] = parts[1] }
        }
    }

    public static func recordingLastPick(_ stableID: String, query: String, in entries: [String]) -> [String] {
        let key = normalizedPickQuery(query)
        guard !key.isEmpty else { return entries }
        let kept = entries.filter { $0.components(separatedBy: lastPickSeparator).first != key }
        return Array(([key + lastPickSeparator + stableID] + kept).prefix(lastPickLimit))
    }

    public static func presentation(for row: LaunchPaletteRow) -> CommandCenterItem {
        switch row {
        case let .profile(profile):
            let title = profile.displayName.lowercased() == "shell" ? "Terminal" : profile.displayName
            return item(row, .create, title, profile.detail, "terminal", [profile.id, "launch", "profile"], true, true, "profile:\(profile.id)")
        case let .agentModel(model):
            let stableID = model.harness.map { "agent-model:\(AgentHarnessPaletteRow.slug($0)):\(model.id)" } ?? "agent-model:\(model.id)"
            return item(row, .models, model.displayName, model.providerName, "cpu", [model.id, "agent", "model", "provider"], true, false, stableID)
        case let .agentHarness(harness):
            let name = harness.harness.rawValue
            let subtitle = harness.unavailableReason
                ?? (harness.isDefault ? "Default · Start a \(name) session" : "Start a \(name) session")
            // The empty-query home pins the ready non-default rows under plain
            // New Agent (which is the default's); search finds all three, the
            // default first (`searchItems`).
            return item(row, .create, "\(name) Agent", subtitle, "sparkles", ["new", "agent", "managed"] + harness.keywords, false, true, harness.stableID)
        case let .project(project):
            let subtitle = project.worktreeOf == nil ? project.rootPath : "Worktree · \(project.rootPath)"
            return item(row, .workspacesAndProjects, project.name, subtitle, "folder", ["project", "canvas", "add"], true, true, "project:\(project.id.uuidString)")
        case let .workspace(workspace):
            let count = workspace.projectIds.count
            return item(row, .workspacesAndProjects, workspace.name, "Workspace · \(count) project\(count == 1 ? "" : "s")", "square.grid.2x2", ["switch", "workspace"], true, true, "workspace:\(workspace.id.uuidString)")
        case let .workspaceAction(action, workspace):
            switch action {
            case .renameWorkspace:
                return item(row, .developer, "Rename \(workspace.name)", "Workspace administration", "pencil", ["workspace"], false, false, "workspace-rename:\(workspace.id.uuidString)")
            case .deleteWorkspace:
                return item(row, .developer, "Delete \(workspace.name)", "Workspace administration", "trash", ["workspace", "remove"], false, false, "workspace-delete:\(workspace.id.uuidString)")
            default:
                return actionPresentation(action, row: row)
            }
        case let .jumpToTile(tile):
            let category: CommandCenterCategory = tile.attentionReason == nil ? .agentsAndTiles : .needsYou
            let kind = tile.kind?.displayName ?? "Tile"
            var subtitleParts: [String] = []
            if let attention = tile.attentionReason { subtitleParts.append(attention.displayName) }
            if let status = tile.statusLabel, tile.attentionReason == nil { subtitleParts.append(status) }
            if let model = tile.modelDisplayName { subtitleParts.append(model) }
            if let context = tile.contextTitle { subtitleParts.append(context) }
            if subtitleParts.isEmpty { subtitleParts.append(kind) }
            let aliases = ["jump", "go", "tile", kind, tile.kind == .file ? "text editor code editor" : nil, tile.modelID, tile.modelDisplayName, tile.contextTitle, tile.statusLabel, tile.attentionReason?.displayName]
                .compactMap { $0 }
            let icon = tile.kind == .managedAgent ? "sparkles" : "rectangle.on.rectangle"
            return item(row, category, tile.title, subtitleParts.joined(separator: " · "), icon, aliases, tile.attentionReason != nil, true, "tile:\(tile.id.uuidString)")
        case let .jumpToZone(zone):
            return item(row, .agentsAndTiles, zone.title, "Zone", "square.dashed", ["jump", "go", "zone"], false, true, "zone:\(zone.id.uuidString)")
        case let .tilelessAgent(agent):
            // A CLOSED agent draws in History: it is the block you go looking for,
            // so it is never volunteered onto the empty-query home and is never a
            // safe recent (reopening ends its membership, leaving the recent
            // pointing at a section the agent has left).
            //
            // A merely TILE-LESS agent — headless, snoozed or settled — is live
            // work with nowhere to show, so it draws with the other agents, and is
            // promoted to Needs You when it is blocked on the user exactly as a
            // tiled agent would be. Those ARE default-visible: an agent waiting on
            // you must not be something you have to know to search for.
            let attention = agent.attentionReason
            let category: CommandCenterCategory = agent.isClosed
                ? .history
                : (attention == nil ? .agentsAndTiles : .needsYou)
            let lead = agent.isDeleted ? "Deleted" : agent.isClosed ? "Closed" : (attention?.displayName ?? agent.statusLabel ?? "No tile")
            let subtitle = [lead, agent.detail].compactMap { $0 }.joined(separator: " · ")
            let icon = agent.isClosed ? "clock.arrow.circlepath" : "sparkles"
            let aliases = agent.isDeleted
                ? ["history", "deleted", "restore", "recover", "agent"]
                : agent.isClosed
                ? ["history", "closed", "reopen", "agent"]
                : ["agent", "open", "no tile", "headless", attention?.displayName, agent.statusLabel]
                    .compactMap { $0 }
            return item(row, category, agent.displayName, subtitle, icon, aliases,
                        agent.isClosed ? false : attention != nil, false,
                        "tileless-agent:\(agent.agentId.uuidString)")
        case let .action(action):
            return actionPresentation(action, row: row)
        }
    }

    public static func sanitizeRecentIDs(_ ids: [String], rows: [LaunchPaletteRow]) -> [String] {
        let safe = rows.filter(\.isSelectable).map(presentation(for:)).filter(\.isSafeRecent).reduce(into: [String: CommandCenterItem]()) { result, item in
            result[item.stableID] = item
        }
        var seen = Set<String>()
        return ids.filter { safe[$0] != nil && seen.insert($0).inserted }.prefix(recentItemLimit).map { $0 }
    }

    public static func recordingRecent(_ row: LaunchPaletteRow, in ids: [String], succeeded: Bool) -> [String] {
        let presented = presentation(for: row)
        guard succeeded, presented.isSafeRecent else { return ids }
        return Array(([presented.stableID] + ids.filter { $0 != presented.stableID }).prefix(recentItemLimit))
    }

    private static func sections(from items: [CommandCenterItem], order: [CommandCenterCategory]) -> [CommandCenterSection] {
        order.compactMap { category in
            let members = items.filter { $0.category == category }
            return members.isEmpty ? nil : CommandCenterSection(category: category, items: members)
        }
    }

    private static func rankedSections(from items: [CommandCenterItem]) -> [CommandCenterSection] {
        var order: [CommandCenterCategory] = []
        var grouped: [CommandCenterCategory: [CommandCenterItem]] = [:]
        for item in items {
            if grouped[item.category] == nil { order.append(item.category) }
            grouped[item.category, default: []].append(item)
        }
        return order.map { CommandCenterSection(category: $0, items: grouped[$0] ?? []) }
    }

    private static func actionPresentation(_ action: LaunchPaletteAction, row: LaunchPaletteRow) -> CommandCenterItem {
        switch action {
        case .newManagedAgent: return item(row, .create, "Agent", "Start a focused coding session", "sparkles", ["new", "managed", "assistant"], true, true, "action:new-agent")
        case .newHeadlessAgent: return item(row, .developer, "Background agent", "Run without a canvas tile", "bolt.horizontal", ["headless", "tileless"], false, false, "action:headless-agent")
        case .fanOutQueueSelection: return item(row, .developer, "Fan out selected tickets", "Start one agent per selected ticket", "arrow.triangle.branch", ["queue", "batch"], false, false, "action:fan-out")
        case .newNote: return item(row, .create, "Note", "Add a canvas note", "note.text", ["new"], true, true, "action:new-note")
        case .openBoard: return item(row, .actions, "Open board…", "Open a saved project board", "rectangle.split.3x1", ["saved", "reopen", "closed"], false, true, "action:open-board")
        case .newBoard: return item(row, .create, "Board", "Add a kanban board", "rectangle.split.3x1", ["new", "kanban"], true, true, "action:new-board")
        case .newBrowser: return item(row, .create, "Browser", "Open a web tile", "globe", ["new", "web"], true, true, "action:new-browser")
        case .newIOSPreview: return item(row, .create, "iOS Preview", "Run an iPhone or iPad simulator on the canvas", "iphone", ["simulator", "device", "ipad"], true, true, "action:ios-preview")
        case .openFile: return item(row, .create, "Open file…", "Search every file in this project", "doc", ["editor", "text editor", "code editor"], true, true, "action:open-file")
        case .openFileTree: return item(row, .create, "File tree", "Browse project files", "list.bullet.indent", ["open"], true, true, "action:file-tree")
        case .newDiffReview: return item(row, .create, "Diff review", "Review working changes", "plusminus", ["git", "new"], true, true, "action:diff-review")
        case .shareArea: return item(row, .actions, "Share…", "Share the selected tiles, or drag over what to share", "square.and.arrow.up", ["link", "invite", "collaborate"], false, false, "action:share")
        case .fitCanvasToAll: return item(row, .actions, "Show entire canvas", "Fit every tile and zone", "arrow.up.left.and.arrow.down.right", ["fit", "zoom", "all"], true, true, "action:fit-canvas")
        case .focusCurrentTile: return item(row, .actions, "Focus current tile", "Reveal the highlighted tile for work", "scope", ["reveal", "work", "activate"], false, true, "action:focus-current-tile")
        case .previousView: return item(row, .actions, "Previous view", "Return to the last canvas view", "arrow.uturn.backward", ["back"], false, true, "action:previous-view")
        case .previousTile: return item(row, .actions, "Previous tile", "Return to the last focused tile", "arrow.left.to.line", ["back", "jump"], false, true, "action:previous-tile")
        case .previousZone: return item(row, .actions, "Previous zone", "Return to the last focused zone", "arrow.left.to.line.compact", ["back", "jump"], false, true, "action:previous-zone")
        case .showProcesses: return item(row, .actions, "Processes", "What agents left running, and every listening port", "square.stack.3d.up", ["ports", "localhost", "dev server", "background"], false, true, "action:show-processes")
        case .toggleWorkspaceSidebar: return item(row, .developer, "Activity dock", "Show or hide workspace navigation", "sidebar.left", ["toggle", "sidebar"], false, true, "action:activity-dock")
        case let .openURL(url): return item(row, .actions, "Open \(url)", "Browser", "globe", ["url", "web"], false, true, "url:\(url)")
        case let .switchProject(id): return item(row, .workspacesAndProjects, "Switch project", nil, "folder", [], false, true, "project-switch:\(id.uuidString)")
        case let .addProjectToCanvas(id): return item(row, .workspacesAndProjects, "Add project", "Place on this canvas", "folder.badge.plus", [], false, true, "project-add:\(id.uuidString)")
        case .addProject: return item(row, .create, "Project", "Add a folder to this canvas", "folder.badge.plus", ["add", "register", "folder"], true, true, "action:add-project")
        case .newWorkspace: return item(row, .create, "Workspace", "Create a spatial workspace", "square.grid.2x2", ["new"], true, true, "action:new-workspace")
        case let .renameWorkspace(id): return item(row, .developer, "Rename workspace", nil, "pencil", [], false, false, "workspace-rename:\(id.uuidString)")
        case let .deleteWorkspace(id): return item(row, .developer, "Delete workspace", nil, "trash", [], false, false, "workspace-delete:\(id.uuidString)")
        case let .switchWorkspace(id): return item(row, .workspacesAndProjects, "Switch workspace", nil, "square.grid.2x2", [], false, true, "workspace-switch:\(id.uuidString)")
        case .openInspectorForFocusedBrowser: return item(row, .developer, "Inspect current browser", "Open Web Inspector", "wrench.and.screwdriver", ["focused"], false, true, "action:browser-inspector")
        case .revealFocusedTileInFinder: return item(row, .actions, "Reveal in Finder", "Show this tile's file in Finder", "folder", ["finder", "show in finder", "reveal"], false, false, "action:reveal-in-finder")
        case let .spawnHarnessRole(role): return item(row, .developer, role.displayName, "Harness agent", "hammer", ["run", "spawn", "role"], false, false, "harness:\(role.id)")
        case let .jumpToTile(id): return item(row, .agentsAndTiles, "Tile", nil, "rectangle.on.rectangle", ["jump"], false, true, "tile:\(id.uuidString)")
        case let .jumpToZone(id): return item(row, .agentsAndTiles, "Zone", nil, "square.dashed", ["jump"], false, true, "zone:\(id.uuidString)")
        case .createZone: return item(row, .create, "Zone", "Group related canvas work", "square.dashed", ["new", "create"], true, true, "action:create-zone")
        case .renameCurrentZone: return item(row, .actions, "Rename", "This Zone", "pencil", ["zone", "name"], true, false, "zone-action:rename")
        case .pickCurrentZoneColor: return item(row, .actions, "Color", "This Zone", "paintpalette", ["zone", "colour"], true, false, "zone-action:color")
        case .changeCurrentZoneScope: return item(row, .actions, "Change Project/Home", "This Zone · affects future filesystem tiles", "folder", ["zone", "scope", "directory"], true, false, "zone-action:scope")
        case .toggleCurrentZoneAutoLayout: return item(row, .actions, "Auto Layout", "This Zone", "rectangle.3.group", ["zone", "toggle"], true, false, "zone-action:auto-layout")
        case .tidyCurrentZone: return item(row, .actions, "Tidy Now", "This Zone", "wand.and.stars", ["zone", "arrange"], true, false, "zone-action:tidy")
        case .replayGettingStarted: return item(row, .actions, "Replay Getting Started", "Reset learning tasks without changing the canvas", "arrow.counterclockwise", ["onboarding", "tutorial", "learn"], false, false, "action:replay-getting-started")
        case .tidyCanvas: return item(row, .actions, "Tidy canvas", "Fill every zone and give each tile its shape", "rectangle.3.group", ["tidy", "arrange", "layout"], true, true, "action:tidy-canvas")
        case let .updateAgentCLI(harness): return item(row, .actions, "Update \(harness.rawValue)", "A newer version is available", "arrow.down.circle", ["upgrade", "cli", "version"], false, false, "cli-update:\(harness.rawValue)")
        case .checkAgentCLIUpdates: return item(row, .actions, "Check for CLI Updates", "Claude Code, Codex, Gemini and Pi", "arrow.triangle.2.circlepath", ["update", "upgrade", "version"], false, false, "action:check-cli-updates")
        }
    }

    private static func item(_ row: LaunchPaletteRow, _ category: CommandCenterCategory, _ title: String, _ subtitle: String?, _ icon: String, _ aliases: [String], _ defaultVisible: Bool, _ safeRecent: Bool, _ stableID: String) -> CommandCenterItem {
        CommandCenterItem(row: row, category: category, title: title, subtitle: subtitle, iconSystemName: icon, aliases: aliases, isDefaultVisible: defaultVisible, isSafeRecent: safeRecent, stableID: stableID)
    }

    public static func urlCandidate(from query: String) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }

        if let schemeRange = trimmed.range(of: "://") {
            let scheme = String(trimmed[..<schemeRange.lowerBound])
            guard !scheme.isEmpty, scheme.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }) else { return nil }
            return trimmed
        }

        let host = trimmed.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        let hostWithoutPort = host.split(separator: ":", maxSplits: 1).first.map(String.init) ?? host
        guard host.contains(".") || hostWithoutPort == "localhost" else { return nil }
        let scheme = usesLocalHTTP(host: host) ? "http" : "https"
        return "\(scheme)://\(trimmed)"
    }

    private static func usesLocalHTTP(host: String) -> Bool {
        let hostWithoutPort = host.split(separator: ":", maxSplits: 1).first.map(String.init) ?? host
        if hostWithoutPort == "localhost" { return true }
        let octets = hostWithoutPort.split(separator: ".")
        guard octets.count == 4 else { return false }
        return octets.allSatisfy { octet in
            guard let value = Int(octet), String(value) == octet else { return false }
            return (0 ... 255).contains(value)
        }
    }

    public static func isFileURL(_ fileURL: URL, insideProjectRoot projectRoot: URL) -> Bool {
        let fileComponents = fileURL.standardizedFileURL.pathComponents
        let rootComponents = projectRoot.standardizedFileURL.pathComponents
        guard fileComponents.count > rootComponents.count else { return false }
        return Array(fileComponents.prefix(rootComponents.count)) == rootComponents
    }
}

/// Everything a keystroke needs, computed once when the palette opens:
/// each row's presentation, its lowercased vocabulary and its rank inputs.
/// A keystroke then costs one pass of `contains` over prepared strings.
public struct CommandCenterSearchIndex: Sendable {
    struct Entry: Sendable {
        let item: CommandCenterItem
        let lowerTitle: String
        let titleText: CommandCenterSearchText
        let categoryRank: Int
        let matcher: CommandCenterRowMatcher
        let presentationText: CommandCenterSearchText
        /// Set for a find target (tile, zone, agent, project, workspace) whose
        /// title is its own name rather than a kind's default ("Shell",
        /// "Terminal 2", "Untitled Tile").
        let specificTitle: CommandCenterSearchText?
        /// New <Harness> Agent rows: default first, then `AgentHarness` order.
        let harnessOrder: Int?

        init(row: LaunchPaletteRow) {
            let item = LaunchPaletteModel.presentation(for: row)
            self.item = item
            lowerTitle = item.title.lowercased()
            titleText = CommandCenterSearchText([LaunchPaletteModel.normalizedPickQuery(item.title)])
            categoryRank = [CommandCenterCategory.needsYou, .agentsAndTiles, .workspacesAndProjects, .actions, .create, .models, .developer]
                .firstIndex(of: item.category) ?? 99
            matcher = row.matcher
            titleWords = item.title.lowercased().precomposedStringWithCanonicalMapping
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map { Array($0.utf8) }
            aliasWords = item.aliases.flatMap {
                $0.lowercased().precomposedStringWithCanonicalMapping
                    .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { Array($0.utf8) }
            }
            presentationText = CommandCenterSearchText(([item.title, item.subtitle ?? ""] + item.aliases).map { $0.lowercased() })
            switch row {
            case .jumpToTile, .jumpToZone, .tilelessAgent, .project, .workspace:
                specificTitle = row.isSelectable && !CommandCenterIntent.isGenericTitle(lowerTitle) ? titleText : nil
            default:
                specificTitle = nil
            }
            if case let .agentHarness(harness) = row {
                harnessOrder = (harness.isDefault ? 0 : 1) * 100 + (AgentHarness.allCases.firstIndex(of: harness.harness) ?? 0)
            } else {
                harnessOrder = nil
            }
        }

        /// The title split into words ("Change Project/Home" → change, project, home).
        let titleWords: [[UInt8]]

        /// The words of the row's aliases, its deliberate nicknames.
        let aliasWords: [[UInt8]]

        /// How well the query's words fit this row, worst word wins: 3 when each starts
        /// a title word ("ope file" → "Open file"), 4 when one starts an alias word
        /// instead ("editor" → "Open file"), 5 when one is, from three letters, an
        /// in-order subsequence of a title word ("opn fil"); nil when any fits none.
        /// Extending a word can only lose rows, except that a word reaching three
        /// letters gains subsequence matches (`matchingPositions` accounts for it).
        func fuzzyTier(_ query: CommandCenterSearchQuery) -> Int? {
            guard !query.tokens.isEmpty else { return nil }
            var tier = 3
            for token in query.tokens {
                if titleWords.contains(where: { $0.starts(with: token) }) { continue }
                if aliasWords.contains(where: { $0.starts(with: token) }) { tier = max(tier, 4); continue }
                guard token.count >= 3,
                      titleWords.contains(where: { word in
                          guard word.first == token.first else { return false }
                          var rest = token.makeIterator()
                          var next = rest.next()
                          for byte in word where byte == next { next = rest.next() }
                          return next == nil
                      }) else { return nil }
                tier = 5
            }
            return tier
        }

        func matches(_ query: CommandCenterSearchQuery) -> Bool {
            matcher.matches(query) || query.tokens.allSatisfy(presentationText.contains) || fuzzyTier(query) != nil
        }
    }

    let entries: [Entry]
    /// UTF-8 of every find target's specific title (see `Entry.specificTitle`).
    let specificTitles: [CommandCenterSearchText]
    let sortedTitles: [String]
    /// Odd numbers, so a title outside the index slots between two (`titleOrder(for:)`).
    let titleOrders: [Int]
    let positionByStableID: [String: Int]
    /// Rows whose match can appear as a query grows: an action matches when a
    /// typed word CONTAINS one of its words ("newx" ⊃ "new"), which "ne" does
    /// not. Every other matcher only loses rows as a query is extended.
    let actionPositions: [Int]

    /// The rank a title not in the index would take: even, between neighbours.
    func titleOrder(for lowerTitle: String) -> Int {
        var low = 0, high = sortedTitles.count
        while low < high {
            let mid = (low + high) / 2
            if sortedTitles[mid] < lowerTitle { low = mid + 1 } else { high = mid }
        }
        if low < sortedTitles.count, sortedTitles[low] == lowerTitle { return low * 2 + 1 }
        return low * 2
    }

    /// Selectable creation rows by stable id: where an intent can point.
    let creatable: Set<String>

    public init(rows: [LaunchPaletteRow]) {
        let built = rows.map(Entry.init(row:))
        entries = built
        specificTitles = built.compactMap(\.specificTitle)
        // Alphabetical rank of every title, so ranking compares integers.
        let titles = Array(Set(built.map(\.lowerTitle))).sorted()
        sortedTitles = titles
        let rankByTitle = Dictionary(uniqueKeysWithValues: titles.enumerated().map { ($1, $0 * 2 + 1) })
        titleOrders = built.map { rankByTitle[$0.lowerTitle] ?? 0 }
        actionPositions = built.indices.filter { if case .action = built[$0].matcher.kind { return true }; return false }
        positionByStableID = built.enumerated().reduce(into: [String: Int]()) { result, pair in
            if result[pair.element.item.stableID] == nil { result[pair.element.item.stableID] = pair.offset }
        }
        creatable = Set(zip(rows, built).compactMap { row, entry in
            row.isSelectable && entry.item.category == .create ? entry.item.stableID : nil
        })
    }

    public var count: Int { entries.count }

    /// Positions of the rows matching `query`, in row order. When `query`
    /// extends the cached one, only the cached matches (and the
    /// non-monotonic rows) are tested again.
    func matchingPositions(_ query: CommandCenterSearchQuery, cache: inout CommandCenterSearchNarrowing.Matches?) -> [Int] {
        let candidates: [Int]
        // The matchers use normalized bytes. Composition can replace the last
        // character, so narrow only when those bytes really extend the cache.
        // A word of three letters or more may match as a typo-tolerant subsequence, which
        // a shorter word did not: "tm" can fail a row that "tml" matches. Narrow only
        // while no cached word grows across that line.
        if let cached = cache, cached.indexCount == entries.count,
           CommandCenterSearchText(bytes: query.whole).hasPrefix(cached.query),
           !zip(cached.query.split(separator: 32), query.tokens).contains(where: { $0.count < 3 && $1.count >= 3 }) {
            candidates = Array(Set(cached.positions).union(actionPositions)).sorted()
        } else {
            candidates = Array(entries.indices)
        }
        var result: [Int] = []
        result.reserveCapacity(candidates.count)
        for position in candidates where entries[position].matches(query) { result.append(position) }
        cache = .init(query: query.whole, positions: result, indexCount: entries.count)
        return result
    }
}

/// What the last keystroke matched, so the next one (which usually extends
/// it) re-tests those rows rather than every row. One per row set: the palette
/// replaces it whenever its rows change.
public final class CommandCenterSearchNarrowing {
    struct Matches {
        let query: [UInt8]
        let positions: [Int]
        let indexCount: Int
    }

    var typed: Matches?
    var remainder: Matches?

    public init() {}
}

/// What a typed query is for. Deterministic, no model: a create verb or a bare
/// kind noun means make one; a query that starts a specific tile's (or zone's,
/// agent's, project's, workspace's) own name means find it.
public struct CommandCenterIntent: Equatable, Sendable {
    /// The creation row that leads; nil when the query is a search.
    public let createStableID: String?
    /// The argument to a verb when interpreted as intent ("new term" → "term").
    public let remainder: String?

    enum TitlePriority: Equatable, Sendable {
        case none
        case typed
        case openDestination
    }
    let titlePriority: TitlePriority

    public static let createVerbs: Set<String> = ["new", "create", "add", "start", "make", "launch", "spawn", "open"]

    /// Kind nouns, in priority order for a shared prefix, and the creation row
    /// each one means.
    public static let kindNouns: [(nouns: [String], stableID: String)] = [
        (["agent", "agents"], "action:new-agent"),
        (["claude", "claude code"], "action:new-agent:claude-code"),
        (["codex"], "action:new-agent:codex"),
        (["terminal", "terminals", "shell", "zsh", "bash", "console", "tty"], "profile:shell"),
        (["browser", "browsers", "web", "website"], "action:new-browser"),
        (["note", "notes"], "action:new-note"),
        (["board", "kanban"], "action:new-board"),
        (["workspace"], "action:new-workspace"),
        (["diff", "diff review"], "action:diff-review"),
        (["ios", "simulator", "iphone"], "action:ios-preview"),
    ]

    /// A bare noun needs this many letters to mean create ("te" could be
    /// anything; "ter" is a terminal). After a verb, one letter is enough.
    public static let bareNounMinimumLength = 3

    private static let genericTitles: Set<String> = Set(kindNouns.flatMap(\.nouns))
        .union(TileKind.allCases.map { $0.displayName.lowercased() })
        .union(["untitled tile", "claude cli", "codex cli", "neovim", "custom", "new agent", "tile", "zone"])

    /// A title that names a kind rather than a thing: "Shell", "Terminal 2",
    /// "Untitled Tile". Typing it is asking for the kind.
    public static func isGenericTitle(_ lowerTitle: String) -> Bool {
        let stripped = lowerTitle.trimmingCharacters(in: CharacterSet.decimalDigits.union(.whitespaces).union(CharacterSet(charactersIn: "#")))
        return stripped.isEmpty || genericTitles.contains(stripped)
    }

    public static func noun(for text: String, minimumLength: Int) -> String? {
        guard text.count >= minimumLength else { return nil }
        return kindNouns.first { $0.nouns.contains { $0.hasPrefix(text) } }?.stableID
    }

    static func read(_ normalized: String, query: CommandCenterSearchQuery, index: CommandCenterSearchIndex) -> CommandCenterIntent {
        if let verb = query.words.first, createVerbs.contains(verb), query.words.count > 1 {
            // The verb is part of the text the user meant when the whole query
            // starts an existing title ("open board", "launch notes").
            if index.entries.contains(where: { $0.titleText.hasPrefix(query.whole) && $0.item.row.isSelectable }) {
                return CommandCenterIntent(createStableID: nil, remainder: nil, titlePriority: .typed)
            }

            let rest = query.words.dropFirst().joined(separator: " ")
            let bytes = Array(rest.utf8)
            if verb == "open", index.specificTitles.contains(where: { $0.contains(bytes) }) {
                return CommandCenterIntent(createStableID: nil, remainder: rest, titlePriority: .openDestination)
            }
            let target = noun(for: rest, minimumLength: 1).flatMap { index.creatable.contains($0) ? $0 : nil }
            return CommandCenterIntent(createStableID: target, remainder: rest, titlePriority: .none)
        }

        let search = CommandCenterIntent(createStableID: nil, remainder: nil, titlePriority: .none)
        var startsSpecificName = false
        for title in index.specificTitles where title.hasPrefix(query.whole) {
            if title.bytes.count == query.whole.count { return search }
            startsSpecificName = true
        }
        let target: String?
        if let exact = kindNouns.first(where: { $0.nouns.contains(normalized) }) {
            // A whole kind noun means the kind, even when a tile's name starts
            // with it ("codex" with a "Codex review" tile on the canvas).
            target = exact.stableID
        } else {
            guard !startsSpecificName else { return search }
            target = noun(for: normalized, minimumLength: bareNounMinimumLength)
        }
        guard let target, index.creatable.contains(target) else { return search }
        return CommandCenterIntent(createStableID: target, remainder: nil, titlePriority: .none)
    }
}
