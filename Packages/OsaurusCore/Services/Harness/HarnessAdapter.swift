//
//  HarnessAdapter.swift
//  osaurus
//
//  The extension point for harness protocols. An adapter turns a runtime plus
//  a chat's launch context into a process to start, and a codec translates
//  that process's JSONL in both directions.
//

import Foundation

/// What Osaurus renders from a harness, in protocol-neutral form.
public enum HarnessEvent: Sendable, Equatable {
    case text(String)
    case reasoning(String)
    case toolStarted(callId: String?, name: String)
    /// `message` replaces the generic failure text on the tool card. It is a
    /// fixed Osaurus string, never the tool's raw result.
    case toolFinished(callId: String?, name: String, isError: Bool, message: String? = nil)
    /// What the call was given, as JSON, and what came of it, sent before
    /// `toolFinished`. Unmasked, and never shown on the tool card: they are
    /// for `ChatToolTraces`, which masks them.
    case toolArguments(callId: String, name: String, json: Data)
    case toolResult(HarnessToolResult)
    /// A status line worth showing inline (retry, compaction, rate limit,
    /// extension notification).
    case notice(String, isError: Bool)
    /// Claude Code dropped fast mode because usage credits ran out.
    case fastModeUnavailable
    /// The harness is blocked on a question for the user.
    case dialog(HarnessDialogRequest)
    /// `promptTokens` is nil when the harness doesn't report it.
    case stats(outputTokens: Int, tokensPerSecond: Double, stopReason: String?, promptTokens: Int? = nil)
    /// How full the harness's own context is, as it reports it.
    case contextUsage(HarnessContextUsage)
    case turnCompleted
    case turnFailed(HarnessError)
    /// The harness ended a turn it had started itself (to handle a finished
    /// background task) and that answered no message still open. `isEmpty`
    /// when it never ran.
    case ownTurnEnded(error: HarnessError?, isEmpty: Bool)
    /// The harness has the sent message in its conversation: it said so, or,
    /// for one that never says, it answered.
    case messageTaken
}

/// What came of a tool call, as the harness reports it.
public struct HarnessToolResult: Sendable, Equatable {
    public struct FileChange: Sendable, Equatable {
        public var path: String
        public var isNew: Bool
        /// Nil when the harness doesn't say.
        public var added: Int?
        public var removed: Int?
        public var diff: String?
    }

    public var callId: String
    public var isError: Bool
    /// The text the model got.
    public var output: String?
    public var changes: [FileChange] = []
}

public struct HarnessDialogRequest: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case select(options: [String])
        case confirm(message: String?)
        case input(placeholder: String?)
        case editor(prefill: String?)
    }

    public let id: String
    public let title: String
    public let kind: Kind

    public init(id: String, title: String, kind: Kind) {
        self.id = id
        self.title = title
        self.kind = kind
    }
}

public enum HarnessDialogResponse: Sendable, Equatable {
    case value(String)
    case confirmed(Bool)
    case cancelled
}

public struct HarnessImage: Sendable, Equatable {
    public let data: Data
    public let mimeType: String

    public init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }
}

/// The newest user message — the only thing a harness receives per turn; it
/// keeps its own history. One that moved here mid-chat also gets what it
/// missed, as `background`.
public struct HarnessUserMessage: Sendable, Equatable {
    /// A background to use instead after a relaunch; nil text for none.
    public struct RetryBackground: Sendable, Equatable {
        public var text: String?
    }

    public var text: String
    public var images: [HarnessImage]
    /// Earlier turns of the chat (`HistoryHandoff`), kept apart from what the
    /// person wrote.
    public var background: String?
    /// When the session to resume turns out not to exist.
    public var ifSessionIsNew: RetryBackground?
    /// When the session to create turns out to exist.
    public var ifSessionExists: RetryBackground?

    public init(text: String, images: [HarnessImage] = []) {
        self.text = text
        self.images = images
    }
}

/// Everything about a chat that decides how its harness process is started.
/// A change in any `fingerprint` field relaunches the process before the
/// next message.
struct HarnessLaunchContext: Sendable {
    enum SessionMode: Sendable, Equatable {
        /// Let the adapter decide whether there is a conversation to resume.
        case automatic
        case forceResume
        case forceNew
    }

    var runtime: HarnessRuntime
    var chatId: UUID
    var agentId: UUID
    var agentName: String
    var workingDirectory: URL
    /// True when `workingDirectory` is a user-selected folder rather than the
    /// per-chat scratch directory.
    var isUserFolder: Bool
    /// The agent's own persona/system prompt. Osaurus's composed agent prompt
    /// is never sent; the harness brings its own.
    var systemPrompt: String?
    var claudeCode: ClaudeCodeAgentConfig
    var osaurusCLIPath: String?
    var apiBase: String?
    var serverReachable: Bool
    var sessionMode: SessionMode = .automatic
    /// Optional flags the installed Claude Code accepts.
    var claudeCodeFeatures: ClaudeCodeCLIFeatures = .none
    /// The agent's Osaurus tools for this launch (`HarnessToolSurface`).
    /// Unused by the Architect, whose surface is fixed.
    var osaurusToolNames: Set<String> = []
    /// The Default agent's teammate routing note, appended once its Osaurus
    /// tools attach.
    var teammateRoutingNote: String?
    /// The chat's Claude Code fast mode (`/fast`). Part of the fingerprint:
    /// a non-interactive session reads it only at launch.
    var fastMode = false
    /// The chat's Claude Code session when it isn't the chat's own id
    /// (`ClaudeCodeSessionIdStore`). Part of the fingerprint: a process that
    /// still runs holds the session it was launched with.
    var claudeSessionId: UUID?
    /// Runs with less than the agent's own options allow, because the chat
    /// holds an unchecked reply.
    var isLimited = false

    struct Fingerprint: Hashable {
        let runtime: HarnessRuntime
        let agentId: UUID
        let workingDirectory: String
        let systemPrompt: String?
        let claudeCode: ClaudeCodeAgentConfig
        let serverReachable: Bool
        let osaurusToolNames: Set<String>
        let teammateRoutingNote: String?
        let fastMode: Bool
        let claudeSessionId: UUID?
        let isLimited: Bool

        /// Whether this is `full` with only the chat's limit still on, so a
        /// message meant for `full` can go to it: it can do less, never more.
        func isLimitedForm(of full: Self) -> Bool {
            isLimited && !full.isLimited && claudeCode == full.claudeCode.limited && runtime == full.runtime
                && agentId == full.agentId && workingDirectory == full.workingDirectory
                && systemPrompt == full.systemPrompt && fastMode == full.fastMode
                && claudeSessionId == full.claudeSessionId && osaurusToolNames.isSubset(of: full.osaurusToolNames)
        }
    }

    /// The Architect keeps its fixed persona and tool surface on every
    /// harness; the runtime's own tool options don't apply to it.
    var isArchitect: Bool { agentId == Agent.architectId }

    var fingerprint: Fingerprint {
        Fingerprint(
            runtime: runtime,
            agentId: agentId,
            workingDirectory: workingDirectory.standardizedFileURL.path,
            systemPrompt: systemPrompt,
            claudeCode: claudeCode,
            serverReachable: serverReachable,
            osaurusToolNames: osaurusToolNames,
            teammateRoutingNote: teammateRoutingNote,
            fastMode: fastMode,
            claudeSessionId: claudeSessionId,
            isLimited: isLimited
        )
    }
}

/// What to start, plus files to delete when the process is gone.
struct HarnessLaunchPlan: Sendable {
    var spec: HarnessProcess.LaunchSpec
    var temporaryFiles: [URL] = []
}

/// The documented environment every harness process receives.
enum HarnessEnvironment {
    static let chatId = "OSAURUS_CHAT_ID"
    static let agentId = "OSAURUS_AGENT_ID"
    static let agentToken = "OSAURUS_AGENT_TOKEN"
    static let apiBase = "OSAURUS_API_BASE"
    static let workingDirectory = "OSAURUS_WORKING_DIRECTORY"
    static let bridgeGrant = HarnessGrantStore.environmentKey

    /// Inherited variables no harness should see. `CLAUDECODE` makes a nested
    /// `claude` refuse to start; the bridge grant must only ever be the one
    /// Osaurus minted for this process.
    static let alwaysRemoved: Set<String> = ["CLAUDECODE", HarnessGrantStore.environmentKey]

    static func contract(context: HarnessLaunchContext, token: String?) -> [String: String] {
        var env: [String: String] = [
            chatId: context.chatId.uuidString.lowercased(),
            agentId: context.agentId.uuidString.lowercased(),
            workingDirectory: context.workingDirectory.path,
        ]
        if let apiBase = context.apiBase { env[Self.apiBase] = apiBase }
        if let token {
            env[agentToken] = token
            env[bridgeGrant] = token
        }
        return env
    }
}

protocol HarnessAdapter: Sendable {
    var runtime: HarnessRuntime { get }

    /// Tool scope for this process's agent token: nil defers to the agent's
    /// tool policy; a set is an exact allow-list (empty = MCP refused).
    func tokenToolScope(context: HarnessLaunchContext) -> Set<String>?
    func tokenAllowsConfigWrites(context: HarnessLaunchContext) -> Bool

    func launchPlan(context: HarnessLaunchContext, token: String?) throws -> HarnessLaunchPlan
    func makeCodec() -> HarnessCodec

    /// After a fresh process fails its first turn: the session mode to retry
    /// with once, or nil to surface the failure.
    func retryMode(after error: HarnessError, context: HarnessLaunchContext) -> HarnessLaunchContext.SessionMode?
}

extension HarnessAdapter {
    func retryMode(after error: HarnessError, context: HarnessLaunchContext) -> HarnessLaunchContext.SessionMode? {
        nil
    }
}

/// Per-process protocol state. Owned and driven by one `HarnessSession`.
protocol HarnessCodec: AnyObject {
    /// Records that start a turn.
    func beginTurn(_ message: HarnessUserMessage) throws -> [Data]
    /// Decode one stdout record into events, plus any records the protocol
    /// requires writing back.
    func decode(line: Data) -> (events: [HarnessEvent], replies: [Data])
    /// Records that stop the running turn.
    func interruptRecords() -> [Data]
    func dialogResponse(id: String, response: HarnessDialogResponse) -> Data?
    /// Dialogs the harness is still waiting on.
    var pendingDialogIds: [String] { get }
    /// Work the harness reported still running in the background (by its
    /// own task id), which can outlast the turn that started it. Empty for
    /// a protocol that doesn't report it.
    var liveBackgroundTaskIds: Set<String> { get }
    /// A background task ended and the harness will answer it in a turn of
    /// its own that hasn't finished yet.
    var awaitsBackgroundFollowUp: Bool { get }
    /// The harness is in a turn, whoever started it. Always false for a
    /// protocol whose harness starts none itself.
    var isTurnRunning: Bool { get }
    /// `isTurnRunning` is known, so silence with no turn running means the
    /// harness isn't working on a message.
    var reportsTurns: Bool { get }
    /// The harness names the messages it takes (`.messageTaken`), so one it
    /// never named didn't reach it.
    var confirmsMessages: Bool { get }
    /// Subagents running now, in the reply or in the background. Nil for a
    /// protocol that doesn't report them.
    var runningSubagentCount: Int? { get }
}

extension HarnessCodec {
    var liveBackgroundTaskIds: Set<String> { [] }
    var awaitsBackgroundFollowUp: Bool { false }
    var isTurnRunning: Bool { false }
    var reportsTurns: Bool { false }
    var confirmsMessages: Bool { false }
    var runningSubagentCount: Int? { nil }
}

enum HarnessAdapters {
    static func adapter(for runtime: HarnessRuntime) -> HarnessAdapter {
        switch runtime.kind {
        case .claudeCode: return ClaudeCodeHarnessAdapter(runtime: runtime)
        case .piRPC: return PiRPCAdapter(runtime: runtime)
        }
    }
}

enum HarnessJSON {
    static func encode(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }

    static func object(_ line: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }
}
