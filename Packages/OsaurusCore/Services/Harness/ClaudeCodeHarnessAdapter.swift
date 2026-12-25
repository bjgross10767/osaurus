//
//  ClaudeCodeHarnessAdapter.swift
//  osaurus
//
//  Claude Code over `--input-format stream-json`: one process per chat, one
//  `user` line per message, one `result` frame per turn. The conversation
//  lives in Claude Code's own session store, keyed by the Osaurus chat id, so
//  a relaunch resumes it with `--resume`.
//

import Foundation

struct ClaudeCodeHarnessAdapter: HarnessAdapter {
    let runtime: HarnessRuntime

    /// Inherited variables that would change how `claude` authenticates.
    /// `ANTHROPIC_API_KEY` silently moves the run off the user's Claude
    /// subscription onto API billing.
    static let removedEnvironment: Set<String> = ["ANTHROPIC_API_KEY"]

    func tokenToolScope(context: HarnessLaunchContext) -> Set<String>? {
        if context.isArchitect { return HarnessGrantStore.architectToolNames }
        let config = context.claudeCode
        guard config.mode == .agent, config.osaurusTools else { return [] }
        return context.osaurusToolNames
    }

    func tokenAllowsConfigWrites(context: HarnessLaunchContext) -> Bool {
        let config = context.claudeCode
        return !context.isArchitect && config.mode == .agent && config.osaurusTools
            && context.osaurusToolNames.contains(HarnessGrantStore.configWriteToolName)
    }

    /// `osaurus_config` only ever runs for the Default agent, so a custom
    /// agent's opt-in is ignored rather than handed a tool that always refuses.
    static func allowsConfigWrites(agentId: UUID, _ config: ClaudeCodeAgentConfig) -> Bool {
        config.allowOsaurusConfigWrites && agentId == Agent.defaultId
    }

    /// Why an agent-mode run has no Osaurus tools; nil once they attach.
    static func toolsUnavailableReason(
        _ context: HarnessLaunchContext,
        attached: Bool
    ) -> ClaudeCodeConfiguration.OsaurusToolsUnavailableReason? {
        if attached { return nil }
        if !context.claudeCode.osaurusTools { return .notEnabled }
        if context.osaurusToolNames.isEmpty { return .agentToolsOff }
        if context.osaurusCLIPath == nil { return .bridgeMissing }
        return .serverNotRunning
    }

    func launchPlan(context: HarnessLaunchContext, token: String?) throws -> HarnessLaunchPlan {
        let config = context.claudeCode
        var temporaryFiles: [URL] = []
        let privateDirectory = HarnessScratch.privateDirectory(chatId: context.chatId)

        var arguments = [
            "--print",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            // Only MCP servers Osaurus passes may load, never the user's
            // terminal configuration.
            "--strict-mcp-config",
            "--model", config.resolvedModel,
        ]
        if let effort = config.resolvedEffort {
            arguments += ["--effort", effort.rawValue]
        }
        // Non-interactive runs ignore the `showThinkingSummaries` setting and
        // stream empty thinking deltas; only the explicit flag requests
        // summaries, so the reasoning panel has text to show.
        arguments += ["--thinking-display", "summarized"]
        if context.claudeCodeFeatures.systemPromptSnapshot {
            // A relaunch re-reads the prompt (new instructions, a tool note
            // that changed with the server) instead of replaying turn one's.
            arguments += ["--system-prompt-snapshot", "off"]
        }

        let sessionId = context.chatId.uuidString.lowercased()
        let environmentForLookup = runtime.environment
        let resume: Bool
        switch context.sessionMode {
        case .forceResume: resume = true
        case .forceNew: resume = false
        case .automatic:
            resume = ClaudeCodeSessionLocator.sessionExists(id: sessionId, environment: environmentForLookup)
        }
        arguments += resume ? ["--resume", sessionId] : ["--session-id", sessionId]

        var bridgeAttached = false
        var architectBridgeMissing = false
        switch context.isArchitect ? .agent : config.mode {
        case .agent where context.isArchitect:
            // The Architect's surface is fixed: its Osaurus tools and no
            // built-ins, whatever the Claude Code options say.
            arguments += ["--permission-mode", "dontAsk", "--tools", ""]
            if context.serverReachable, let cliPath = context.osaurusCLIPath,
                let json = ClaudeCodeConfiguration.mcpConfigJSON(
                    cliPath: cliPath,
                    patterns: ClaudeCodeConfiguration.architectToolPatterns,
                    bridgeGrant: token,
                    port: context.apiBase.flatMap { URL(string: $0)?.port }
                )
            {
                let url = try HarnessScratch.writePrivateFile(
                    named: "mcp-config-\(UUID().uuidString).json",
                    contents: json,
                    in: privateDirectory
                )
                temporaryFiles.append(url)
                arguments += ["--mcp-config", url.path]
                let allowed = ClaudeCodeConfiguration.namespaced(ClaudeCodeConfiguration.architectToolPatterns)
                arguments += ["--allowedTools", allowed.joined(separator: ",")]
            } else {
                architectBridgeMissing = true
            }
        case .textOnly:
            arguments += ["--tools", ""]
        case .agent:
            // Fail-closed: anything not allow-listed is denied, not prompted.
            arguments += ["--permission-mode", "dontAsk"]
            var allowed = ClaudeCodeConfiguration.defaultAllowedTools
            if config.allowWrites {
                allowed.append(ClaudeCodeConfiguration.scopedWriteRule(root: context.workingDirectory))
            }
            if config.allowShell { allowed += ClaudeCodeConfiguration.shellTools }
            let osaurusTools = context.osaurusToolNames.sorted()
            if config.osaurusTools, context.serverReachable, let cliPath = context.osaurusCLIPath,
                let json = ClaudeCodeConfiguration.mcpConfigJSON(
                    cliPath: cliPath,
                    patterns: osaurusTools,
                    bridgeGrant: token,
                    port: context.apiBase.flatMap { URL(string: $0)?.port }
                )
            {
                let url = try HarnessScratch.writePrivateFile(
                    named: "mcp-config-\(UUID().uuidString).json",
                    contents: json,
                    in: privateDirectory
                )
                temporaryFiles.append(url)
                arguments += ["--mcp-config", url.path]
                allowed += ClaudeCodeConfiguration.namespaced(osaurusTools)
                bridgeAttached = true
            }
            arguments += ["--allowedTools", allowed.joined(separator: ",")]
            let available = ClaudeCodeConfiguration.availableBuiltinTools(
                allowWrites: config.allowWrites,
                allowShell: config.allowShell
            )
            arguments += ["--tools", available.joined(separator: ",")]
            let hidden = ClaudeCodeConfiguration.hiddenBuiltinTools(
                allowWrites: config.allowWrites,
                allowShell: config.allowShell
            )
            arguments += ["--disallowedTools", hidden.joined(separator: ",")]
        }

        var promptParts: [String] = []
        if let systemPrompt = context.systemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
            !systemPrompt.isEmpty
        {
            promptParts.append(systemPrompt)
        }
        if architectBridgeMissing {
            promptParts.append(
                ClaudeCodeConfiguration.architectToolsUnavailableNote(
                    reason: context.osaurusCLIPath == nil ? .bridgeMissing : .serverNotRunning
                )
            )
        } else if !context.isArchitect, config.mode == .agent {
            promptParts.append(
                ClaudeCodeConfiguration.osaurusToolsSystemNote(
                    tools: bridgeAttached ? context.osaurusToolNames : [],
                    reason: Self.toolsUnavailableReason(context, attached: bridgeAttached)
                )
            )
            if bridgeAttached, let routing = context.teammateRoutingNote {
                promptParts.append(routing)
            }
        }
        if let note = ClaudeCodeFastMode.systemPromptNote(enabled: context.fastMode) {
            promptParts.append(note)
        }
        if !promptParts.isEmpty {
            // A file, not `--append-system-prompt`: argv is visible to every
            // process the user runs.
            let url = try HarnessScratch.writePrivateFile(
                named: "system-prompt-\(UUID().uuidString).md",
                contents: promptParts.joined(separator: "\n\n"),
                in: privateDirectory
            )
            temporaryFiles.append(url)
            arguments += ["--append-system-prompt-file", url.path]
        }

        arguments += runtime.resolvedArguments(
            chatId: context.chatId,
            agentId: context.agentId,
            workingDirectory: context.workingDirectory
        )
        if context.fastMode {
            // Non-interactive sessions take fast mode only from `--settings`
            // at start; merged so a runtime's own settings are kept.
            let merge = ClaudeCodeFastMode.mergingSettings(into: arguments)
            arguments = merge.arguments
            if let json = merge.privateSettingsJSON {
                let url = try HarnessScratch.writePrivateFile(
                    named: "settings-\(UUID().uuidString).json",
                    contents: json,
                    in: privateDirectory
                )
                temporaryFiles.append(url)
                arguments = arguments.map {
                    $0.replacingOccurrences(of: ClaudeCodeFastMode.pathPlaceholder, with: url.path)
                }
            }
        }

        var environment = runtime.environment
        if environment["MCP_TOOL_TIMEOUT"] == nil {
            environment["MCP_TOOL_TIMEOUT"] = String(ClaudeCodeConfiguration.mcpToolTimeoutMilliseconds)
        }
        for (key, value) in HarnessEnvironment.contract(context: context, token: token) {
            environment[key] = value
        }

        return HarnessLaunchPlan(
            spec: HarnessProcess.LaunchSpec(
                executable: runtime.executable,
                arguments: arguments,
                environment: environment,
                removingEnvironment: HarnessEnvironment.alwaysRemoved.union(Self.removedEnvironment),
                workingDirectory: context.workingDirectory,
                runtimeName: runtime.displayName
            ),
            temporaryFiles: temporaryFiles
        )
    }

    func makeCodec() -> HarnessCodec {
        ClaudeCodeHarnessCodec(runtime: runtime)
    }

    /// The session file lookup can miss (a `CLAUDE_CONFIG_DIR` the app can't
    /// see, a session pruned by Claude). Both mistakes fail fast with a
    /// recognizable message, so flip the mode once.
    func retryMode(after error: HarnessError, context: HarnessLaunchContext) -> HarnessLaunchContext.SessionMode? {
        let text = (error.errorDescription ?? "").lowercased()
        if text.contains("already in use") { return .forceResume }
        if text.contains("no conversation found") { return .forceNew }
        return nil
    }
}

final class ClaudeCodeHarnessCodec: HarnessCodec {
    private let runtimeName: String
    private let runtime: HarnessRuntime?
    private let rateLimitStore: ClaudeCodeRateLimitStore
    private var decoder = ClaudeCodeStreamDecoder()

    init(runtimeName: String) {
        self.runtimeName = runtimeName
        self.runtime = nil
        self.rateLimitStore = .shared
    }

    init(runtime: HarnessRuntime, rateLimitStore: ClaudeCodeRateLimitStore = .shared) {
        self.runtimeName = runtime.displayName
        self.runtime = runtime
        self.rateLimitStore = rateLimitStore
    }

    var pendingDialogIds: [String] { [] }

    /// The last `background_tasks_changed` set; each frame replaces it.
    private(set) var liveBackgroundTaskIds: Set<String> = []
    /// Set by a `task_notification`, cleared by the next `result` frame
    /// (each notification's turn ends in one).
    private(set) var awaitsBackgroundFollowUp = false
    var isTurnRunning: Bool { decoder.isTurnRunning }
    var runningSubagentCount: Int? { decoder.subagents.runningCount }

    /// The uuid of the message sent last, until a result answers it.
    private var openMessageId: String?
    /// Messages sent before it. A late result naming only these (a stopped
    /// turn's) says nothing about the open one.
    private var earlierMessageIds: Set<String> = []
    /// The message that was open when the last interrupt was written.
    private var interruptedMessageId: String?

    func beginTurn(_ message: HarnessUserMessage) throws -> [Data] {
        var content: [[String: Any]] = []
        for image in message.images {
            content.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": image.mimeType,
                    "data": image.data.base64EncodedString(),
                ],
            ])
        }
        content.append(["type": "text", "text": message.text])
        closeMessage()
        let id = UUID().uuidString.lowercased()
        openMessageId = id
        droppedMessage = false
        return [
            try HarnessJSON.encode([
                "type": "user",
                "uuid": id,
                "message": ["role": "user", "content": content],
            ])
        ]
    }

    private var sawConfirmation = false
    /// An interrupt's receipt said the open message will never run.
    private var droppedMessage = false
    var reportsTurns: Bool { true }
    /// Since 2.1.265 every message taken is named, also one taken into a
    /// turn that was already running.
    var confirmsMessages: Bool {
        if droppedMessage { return true }
        guard let version = decoder.cliVersion else { return sawConfirmation }
        return version.compare("2.1.265", options: .numeric) != .orderedAscending
    }

    private func closeMessage() {
        if let openMessageId { earlierMessageIds.insert(openMessageId) }
        openMessageId = nil
    }

    /// Whether a result ends the turn of the open message. It does when it
    /// lists the message (Claude Code takes one sent during a turn of its own
    /// into that turn), or when a sent message started the turn: a command,
    /// a blocked prompt, an error, or a CLI that lists none.
    private func answersOpenMessage(_ end: ClaudeCodeStreamDecoder.TurnEnd) -> Bool {
        if let openMessageId, end.messageIds.contains(openMessageId) { return true }
        if !end.messageIds.isEmpty, earlierMessageIds.isSuperset(of: end.messageIds) { return false }
        return !end.isSelfStarted
    }

    private func record(status: String, utilization: Double?, resetsAt: Date?, rateLimitType: String?) {
        guard let runtime else { return }
        let entry = ClaudeCodeRateLimitEntry(
            runtime: runtime,
            rateLimitType: rateLimitType,
            status: status,
            utilization: utilization,
            resetsAt: resetsAt
        )
        let store = rateLimitStore
        Task { await store.record(entry) }
    }

    func decode(line: Data) -> (events: [HarnessEvent], replies: [Data]) {
        let decoded = decoder.decode(line: line)
        var events: [HarnessEvent] = []
        var replies: [Data] = []
        var turnEnded = false
        var failure: String?
        let display = ClaudeCodeConfiguration.displayToolName
        if let openMessageId, decoder.lineMessageIds.contains(openMessageId) {
            sawConfirmation = true
            events.append(.messageTaken)
        }
        for event in decoded {
            switch event {
            case .text(let text):
                events.append(.text(text))
            case .reasoning(let text):
                events.append(.reasoning(text))
            case .toolTrace(let trace):
                // The `result` frame's synthetic "close everything" trace is
                // replaced by the turn-end event.
                guard !trace.endRun else { continue }
                if trace.phase == "started" {
                    events.append(.toolStarted(callId: trace.callId, name: display(trace.name)))
                } else {
                    events.append(
                        .toolFinished(callId: trace.callId, name: display(trace.name), isError: trace.isError))
                }
            case .toolDenied(let callId, let name):
                events.append(
                    .toolFinished(
                        callId: callId,
                        name: display(name),
                        isError: true,
                        message: ClaudeCodeConfiguration.permissionDeniedMessage(tool: name)
                    )
                )
            case .toolUnavailable(let callId, let name):
                events.append(
                    .toolFinished(
                        callId: callId,
                        name: display(name),
                        isError: true,
                        message: ClaudeCodeConfiguration.unavailableToolMessage(tool: name)
                    )
                )
            case .controlRequest(let requestId, let subtype):
                if let reply = Self.controlReply(requestId: requestId, subtype: subtype) { replies.append(reply) }
            case .stats(let outputTokens, let tokensPerSecond, let stopReason, let promptTokens):
                events.append(
                    .stats(
                        outputTokens: outputTokens, tokensPerSecond: tokensPerSecond, stopReason: stopReason,
                        promptTokens: promptTokens))
                turnEnded = true
            case .contextUsage(let usage):
                events.append(.contextUsage(usage))
            case .rateLimit(let status, let utilization, let resetsAt, let rateLimitType):
                record(status: status, utilization: utilization, resetsAt: resetsAt, rateLimitType: rateLimitType)
                guard status != "allowed" else { continue }
                let percent = Int(((utilization ?? 0) * 100).rounded())
                events.append(
                    .notice(
                        String(format: L("Claude subscription usage at %d%%"), percent),
                        isError: status != "allowed_warning"
                    )
                )
            case .rateLimitWindow(let status, let utilization, let resetsAt, let rateLimitType):
                record(status: status, utilization: utilization, resetsAt: resetsAt, rateLimitType: rateLimitType)
            case .fastModeUnavailable:
                events.append(.fastModeUnavailable)
            case .failure(let detail):
                failure = detail
            case .backgroundTasks(let ids):
                liveBackgroundTaskIds = ids
            case .backgroundTaskEnded:
                awaitsBackgroundFollowUp = true
            case .interruptReceipt(let stillQueued):
                // Stopped before its turn began: no result will follow.
                if let openMessageId, openMessageId == interruptedMessageId, !decoder.isTurnRunning,
                    !stillQueued.contains(openMessageId)
                {
                    closeMessage()
                    droppedMessage = true
                    events.append(.turnCompleted)
                }
            }
        }
        if turnEnded { awaitsBackgroundFollowUp = false }
        if turnEnded, let end = decoder.lastTurnEnd, !answersOpenMessage(end) {
            // Its numbers aren't the open message's.
            if openMessageId != nil || end.isEmpty {
                events.removeAll { if case .stats = $0 { return true } else { return false } }
            }
            let error = end.isEmpty || !end.isSelfStarted
                ? nil : failure.map { HarnessError.classify(runtime: runtimeName, detail: $0) }
            events.append(.ownTurnEnded(error: error, isEmpty: end.isEmpty))
            return (events, replies)
        }
        if turnEnded { closeMessage() }
        if let failure {
            events.append(.turnFailed(HarnessError.classify(runtime: runtimeName, detail: failure)))
        } else if turnEnded {
            events.append(.turnCompleted)
        }
        return (events, replies)
    }

    /// Nobody can answer a prompt from inside a harness turn, so a
    /// permission question is denied and anything else refused. An
    /// unanswered request would leave the turn waiting forever.
    static func controlReply(requestId: String, subtype: String) -> Data? {
        let response: [String: Any]
        if subtype == "can_use_tool" {
            response = [
                "subtype": "success",
                "request_id": requestId,
                "response": [
                    "behavior": "deny",
                    "message": "Nobody can approve this here. Do not retry it; tell the user what you needed.",
                ],
            ]
        } else {
            response = [
                "subtype": "error",
                "request_id": requestId,
                "error": "Osaurus does not handle \(subtype) requests.",
            ]
        }
        return try? HarnessJSON.encode(["type": "control_response", "response": response])
    }

    func interruptRecords() -> [Data] {
        interruptedMessageId = openMessageId
        decoder.stopForegroundSubagents()
        // `cancel_queued`: a message waiting behind a turn Claude Code
        // started itself must not run after Stop. Older CLIs ignore it.
        let record = try? HarnessJSON.encode([
            "type": "control_request",
            "request_id": "osaurus-interrupt-\(UUID().uuidString)",
            "request": ["subtype": "interrupt", "cancel_queued": true] as [String: Any],
        ])
        return record.map { [$0] } ?? []
    }

    func dialogResponse(id: String, response: HarnessDialogResponse) -> Data? { nil }
}

/// Finds Claude Code's on-disk session for an id, to choose between
/// `--session-id` (new) and `--resume` (existing). Sessions live at
/// `<config dir>/projects/<project>/<id>.jsonl`, under whichever project
/// directory the session started in.
enum ClaudeCodeSessionLocator {
    static func configDirectory(environment: [String: String]) -> URL {
        let override =
            environment["CLAUDE_CONFIG_DIR"]
            ?? ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
        if let override, !override.isEmpty {
            return URL(fileURLWithPath: ExecutableLocator.expandUserPath(override), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true)
    }

    static func sessionExists(id: String, environment: [String: String]) -> Bool {
        let projects = configDirectory(environment: environment).appendingPathComponent("projects", isDirectory: true)
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: projects,
                includingPropertiesForKeys: nil
            )
        else { return false }
        return entries.contains { project in
            FileManager.default.fileExists(atPath: project.appendingPathComponent("\(id).jsonl").path)
        }
    }

    /// The text of each message the session took from its user after `since`,
    /// oldest first. Claude Code writes one down when it begins with it;
    /// tool results and its own notes are left out.
    static func userMessages(of id: String, environment: [String: String], since: Date) -> [String] {
        let projects = configDirectory(environment: environment).appendingPathComponent("projects", isDirectory: true)
        let folders = try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return (folders ?? []).flatMap { folder -> [String] in
            let file = folder.appendingPathComponent("\(id).jsonl")
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return [] }
            return data.split(separator: UInt8(ascii: "\n")).compactMap { line in
                guard line.range(of: Data(#""user""#.utf8)) != nil,
                    let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                    row["type"] as? String == "user", row["isMeta"] as? Bool != true,
                    row["isSidechain"] as? Bool != true,
                    // Written to the millisecond.
                    let at = (row["timestamp"] as? String).flatMap(dates.date(from:)),
                    at.addingTimeInterval(0.001) >= since,
                    let content = (row["message"] as? [String: Any])?["content"]
                else { return nil }
                if let text = content as? String { return text }
                let parts = content as? [[String: Any]] ?? []
                guard !parts.contains(where: { $0["type"] as? String == "tool_result" }) else { return nil }
                return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            }
        }
    }
}

/// Per-chat scratch area: the working directory for chats without a folder,
/// and where per-process private files (system prompt, MCP config) live.
enum HarnessScratch {
    static func root() -> URL {
        OsaurusPaths.root().appendingPathComponent("harness", isDirectory: true)
    }

    static func directory(chatId: UUID) -> URL {
        let dir = root().appendingPathComponent(chatId.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Private per-process files sit beside, not inside, the scratch working
    /// directory so a harness listing its cwd never sees its own token.
    static func privateDirectory(chatId: UUID) -> URL {
        let dir = root().appendingPathComponent(".private", isDirectory: true)
            .appendingPathComponent(chatId.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return dir
    }

    /// Write a file only the current user can read.
    static func writePrivateFile(named name: String, contents: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name, isDirectory: false)
        let created = FileManager.default.createFile(
            atPath: url.path,
            contents: Data(contents.utf8),
            attributes: [.posixPermissions: 0o600]
        )
        guard created else {
            throw HarnessError.launchFailed(runtime: name, detail: L("Couldn't write a temporary file."))
        }
        return url
    }
}
