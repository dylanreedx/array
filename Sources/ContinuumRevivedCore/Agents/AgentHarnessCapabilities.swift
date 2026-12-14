import Foundation

/// One decision per harness per feature. A feature that applies to some CLIs
/// and not others reads it HERE, never from a hand-written list such as
/// `harness == .claudeCode || harness == .codex`: Gemini shipped in 0.7.69 and
/// Managed mode still knew only Claude Code and Codex, because nothing failed
/// when a list was not updated.
///
/// Every property below is an exhaustive `switch` with no `default:`, so a new
/// `AgentHarness` case does not compile until each feature has been decided for
/// it, and an unsupported answer carries its reason. `--harness-parity-check`
/// drives the production surfaces against this table
/// (`docs/internals/providers.md`, "Adding a harness").
///
/// Runner plumbing (argv flags, transcript formats, hook payload shapes, session
/// file locations) stays with the runner; this table is for "does feature X
/// apply to this harness".
public enum HarnessSupport: Equatable, Sendable, CustomStringConvertible {
    case supported
    case unsupported(String)

    public var isSupported: Bool { self == .supported }
    public var reason: String? {
        if case .unsupported(let reason) = self { return reason }
        return nil
    }
    public var description: String { reason.map { "no (\($0))" } ?? "yes" }
}

/// How a Managed lead receives the lead brief.
public enum ManagedLeadBriefChannel: Equatable, Sendable, CustomStringConvertible {
    /// Array's SessionStart hook answers with the brief (`ManagedLeadHookState`).
    case sessionStartHook
    /// The CLI has no hooks; the brief rides the session's system prompt.
    case systemPromptAppend
    case none(String)

    public var description: String {
        switch self {
        case .sessionStartHook: return "SessionStart hook"
        case .systemPromptAppend: return "system prompt"
        case .none(let reason): return "no (\(reason))"
        }
    }
}

public enum AgentHarnessCapability: String, CaseIterable, Sendable {
    /// A top-level agent on this harness can run Managed (helpers are always Free).
    case managedLead
    /// A Managed lead's edit tools are refused (claude argv, codex PreToolUse hook).
    case managedEditDeny
    /// A Managed lead starts with Array's lead tools loaded rather than deferred.
    case managedToolPinning
    /// The Managed task chooser (`ManagedChooser`).
    case managedChooser
    /// Strict lead (`ManagedStrictLead`).
    case managedStrictLead
    /// Array's workspace tools reach the agent over the array_workspace MCP server.
    case workspaceMCP
    /// array_delegate may create a helper on this harness.
    case delegateTarget
    /// Array knows which CLI login an agent runs under (Settings accounts, sign-in).
    case accounts
    /// Settings ▸ Agents ▸ Accounts lists this CLI's logins and switches between them.
    case accountSwitching
    /// Usage-limit pauses, delegation quota refusals and account fallback.
    case usageLimits
    /// A rename by someone else is announced to the agent on its next turn.
    case titleChangeNotice
    /// Array watches the CLI's session files to see another app holding a session.
    case externalSessionDiscovery
    /// The Array | Terminal face switch.
    case terminalFace
}

extension AgentHarness {
    public func supports(_ capability: AgentHarnessCapability) -> Bool { support(capability).isSupported }

    public func support(_ capability: AgentHarnessCapability) -> HarnessSupport {
        switch capability {
        case .managedLead:
            switch self {
            case .claudeCode, .codex, .gemini: return .supported
            case .pi: return .unsupported("pi agents always run Free")
            }
        case .managedEditDeny:
            switch self {
            case .claudeCode, .codex: return .supported
            case .gemini: return .unsupported("agy has no hooks and no disallowed-tools flag")
            case .pi: return .unsupported("pi agents are never Managed")
            }
        case .managedToolPinning:
            switch self {
            case .claudeCode: return .supported
            case .codex, .gemini: return .unsupported("only Claude Code reads the always-load pin")
            case .pi: return .unsupported("pi agents are never Managed")
            }
        case .managedChooser:
            switch self {
            case .claudeCode: return .supported
            case .codex, .gemini: return .unsupported("the chooser is built for Claude Code only")
            case .pi: return .unsupported("pi agents are never Managed")
            }
        case .managedStrictLead:
            switch self {
            case .claudeCode: return .supported
            case .codex, .gemini: return .unsupported("strict lead is built for Claude Code only")
            case .pi: return .unsupported("pi agents are never Managed")
            }
        case .workspaceMCP:
            switch self {
            case .claudeCode, .codex, .gemini: return .supported
            case .pi: return .unsupported("pi gets the workspace tools from its -e extension")
            }
        case .delegateTarget:
            switch self {
            case .claudeCode, .codex, .gemini, .pi: return .supported
            }
        case .accounts:
            switch self {
            case .claudeCode, .codex, .gemini: return .supported
            case .pi: return .unsupported("pi keeps one login per provider inside pi")
            }
        case .accountSwitching:
            switch self {
            case .claudeCode, .codex: return .supported
            case .gemini: return .unsupported("agy has one login; Array cannot point it at another folder")
            case .pi: return .unsupported("pi keeps one login per provider inside pi")
            }
        case .usageLimits:
            switch self {
            case .claudeCode, .codex, .gemini: return .supported
            case .pi: return .unsupported("pi reports no usage limits Array can read")
            }
        case .titleChangeNotice:
            switch self {
            case .claudeCode, .codex: return .supported
            case .gemini: return .unsupported("not wired for agy")
            case .pi: return .unsupported("not wired for pi")
            }
        case .externalSessionDiscovery:
            switch self {
            case .claudeCode, .codex: return .supported
            case .gemini, .pi: return .unsupported("Array does not watch this CLI's session files")
            }
        case .terminalFace:
            switch self {
            case .claudeCode: return .supported
            case .codex: return .unsupported("codex writes no per-process session file, so Array cannot tell when its TUI is busy")
            case .gemini, .pi: return .unsupported("no TUI resume Array can follow")
            }
        }
    }

    /// How a Managed lead on this harness is briefed.
    public var managedLeadBriefChannel: ManagedLeadBriefChannel {
        switch self {
        case .claudeCode, .codex: return .sessionStartHook
        case .gemini: return .systemPromptAppend
        case .pi: return .none("pi agents are never Managed")
        }
    }

    /// The harnesses array_delegate accepts, in `allCases` order.
    public static var delegateTargets: [AgentHarness] { allCases.filter { $0.supports(.delegateTarget) } }

    /// "Claude Code, Codex, Gemini or Pi": the delegate targets as one phrase,
    /// for every text that names them.
    public static var delegateTargetPhrase: String {
        let names = delegateTargets.map(\.rawValue)
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " or " + names.last!
    }
}
