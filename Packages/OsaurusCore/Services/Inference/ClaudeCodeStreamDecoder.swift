//
//  ClaudeCodeStreamDecoder.swift
//  osaurus
//
//  Decodes Claude Code's `--output-format stream-json` NDJSON into typed
//  events. Pure and synchronous so it unit-tests against recorded fixtures
//  without spawning anything.
//
//  Wire shape (verified against CLI 2.1.212 and 2.1.308). Each line is one
//  JSON object:
//
//    {"type":"system","subtype":"init", ...}          session id, tool list
//    {"type":"system","subtype":"status", ...}        "requesting", ...
//    {"type":"system","subtype":"background_tasks_changed","tasks":[...]}
//                                                     full live set of background
//                                                     tasks (CLI 2.1.203 and later; shape from
//                                                     the Agent SDK reference)
//    {"type":"system","subtype":"task_notification", ...}
//                                                     a background task ended; a
//                                                     turn answering it follows
//    {"type":"rate_limit_event","rate_limit_info":{...}}
//    {"type":"stream_event","event":{ <raw Anthropic SSE event> }}
//    {"type":"assistant","message":{...}}             COMPLETE message; only its
//                                                     `usage` (context size) and tool
//                                                     arguments are read
//    {"type":"system","subtype":"compact_boundary", ...}
//    {"type":"user","message":{"content":[{"type":"tool_result",...}]},
//     "tool_use_result":...}                          the text Claude got, and the
//                                                     tool's structured output
//    {"type":"result","subtype":"success", ...}       final usage + stop reason
//                                                     (`TurnEnd`: which messages it
//                                                     answered, what started it)
//    {"type":"control_request","request_id":..., "request":{"subtype":...}}
//                                                     host question; must be answered
//    {"type":"control_response","response":{...}}     receipt for our interrupt
//
//  Two traps that cost visible correctness if missed:
//
//  1. `type: "assistant"` repeats the whole message that the `stream_event`
//     deltas already carried. Emitting both doubles every answer.
//  2. `content_block_delta` is a union. `signature_delta` carries a base64
//     thinking signature and `input_json_delta` carries raw tool arguments —
//     neither is prose, and both must be dropped rather than treated as text.
//     The arguments are read whole from the `assistant` message.
//

import Foundation

/// One decoded event from the CLI stream.
public enum ClaudeCodeStreamEvent: Sendable, Equatable {
    /// Visible assistant prose.
    case text(String)
    /// Reasoning / extended-thinking prose.
    case reasoning(String)
    /// Sanitized tool trace — name, phase, and error state only. Never args
    /// or results.
    case toolTrace(StreamingAgentToolHint.Trace)
    /// What a call of the main conversation was given, as JSON, and what
    /// came of it. Unmasked: only for the owner (`ChatToolTraces`).
    case toolArguments(callId: String, name: String, json: Data)
    case toolResult(HarnessToolResult)
    /// A tool call the CLI's permission rules refused. Replaces the failed
    /// completion trace so the chat can say why, without carrying the result.
    case toolDenied(callId: String?, name: String)
    /// A call to a tool this run doesn't have (hidden, or never existed).
    case toolUnavailable(callId: String?, name: String)
    /// The CLI asks its host something (`can_use_tool` permission prompts)
    /// and waits for a `control_response` with the same `request_id`.
    case controlRequest(requestId: String, subtype: String)
    /// Terminal usage frame. `promptTokens` is the turn's input, cached
    /// reads included, summed over its API calls.
    case stats(outputTokens: Int, tokensPerSecond: Double, stopReason: String?, promptTokens: Int? = nil)
    /// How full Claude Code's own context is: from each new main-loop API
    /// call's `usage`, and again at `result` once `modelUsage` names the
    /// context window.
    case contextUsage(HarnessContextUsage)
    /// Subscription rate-limit notice. Surfaced verbatim rather than retried.
    /// `utilization` and `resetsAt` are absent on many `allowed` frames;
    /// `rateLimitType` names the window (`five_hour`, `seven_day`, ...).
    case rateLimit(status: String, utilization: Double?, resetsAt: Date?, rateLimitType: String?)
    /// Another usage window reported in the same frame, not the one the
    /// frame is about. For the record only, never a notice.
    case rateLimitWindow(status: String, utilization: Double?, resetsAt: Date?, rateLimitType: String)
    /// The CLI reported it is out of usage credits and dropped fast mode.
    case fastModeUnavailable
    /// The CLI reported a failed turn.
    case failure(String)
    /// The full set of background tasks still live (background shell
    /// commands, Monitor watches, background subagents and workflows,
    /// backgrounded MCP calls), by task id. Ambient tasks, which Claude Code
    /// runs for its own operation, are left out.
    case backgroundTasks(Set<String>)
    /// A background task the session started finished, failed or was
    /// stopped (`task_notification`). Claude Code answers it in a turn of
    /// its own, which ends with a `result` frame.
    case backgroundTaskEnded
    /// The CLI's receipt for an interrupt: which of the messages sent to it
    /// will still run. The others it hadn't started get no `result`.
    case interruptReceipt(stillQueued: [String])
}

/// Incremental NDJSON → `ClaudeCodeStreamEvent` decoder.
///
/// Not thread-safe by design: one decoder belongs to one subprocess, driven
/// from that process's single reader.
public struct ClaudeCodeStreamDecoder: Sendable {
    /// `tool_use` id → tool name, so the later `tool_result` (which carries
    /// only `tool_use_id`) can be reported with a human-readable name.
    private var toolNamesByCallId: [String: String] = [:]
    /// The file each open edit call is about.
    private var editedPaths: [String: String] = [:]
    /// Captured from `message_delta` because the terminal `result` frame does
    /// not always repeat it.
    private var lastStopReason: String?
    /// Session id from the `init` frame; diagnostics only.
    private(set) public var sessionId: String?
    /// Model id from the `init` frame.
    private var initModel: String?
    /// The newest main-loop API call's usage, and the message id it came
    /// from (parallel tool calls repeat one message with identical usage).
    private var lastContext: HarnessContextUsage?
    private var lastContextMessageId: String?
    /// The window `modelUsage` reported for the main model on an earlier
    /// `result` of this process.
    private var reportedWindow: Int?

    /// What a `result` frame says about the turn it ends.
    public struct TurnEnd: Sendable, Equatable {
        /// `origin.kind`: what started the turn. Absent for a message sent
        /// without one.
        public var origin: String?
        /// The uuids of the sent messages the turn answered. Claude Code
        /// 2.1.259 and later list them all, earlier versions only the last
        /// (`user_message_uuid`), and the oldest none.
        public var messageIds: [String]
        /// The turn never ran, as for a task closed on resume, or one whose
        /// completion the next turn answers together with others.
        public var isEmpty: Bool

        /// Claude Code began the turn itself: for a finished background task
        /// (`task-notification`), a subagent's report (`peer`), or another
        /// delivery nobody typed. `auto-continuation` is left out, since it
        /// also carries on a command the person sent.
        public var isSelfStarted: Bool {
            ["task-notification", "peer", "coordinator", "channel"].contains(origin)
        }
    }

    /// The sent messages the newest line says its turn answers. A turn's
    /// first reply frame and its result carry them.
    private(set) public var lineMessageIds: [String] = []
    /// `claude_code_version` from the `init` frame.
    private(set) public var cliVersion: String?

    private static func messageIds(_ root: [String: Any]) -> [String] {
        root["user_message_uuids"] as? [String] ?? (root["user_message_uuid"] as? String).map { [$0] } ?? []
    }

    /// The newest `result` frame's.
    private(set) public var lastTurnEnd: TurnEnd?
    /// The main loop is in a turn: `init` opens every one, `result` ends it.
    /// A background subagent's frames, which also arrive between turns,
    /// don't count.
    private(set) public var isTurnRunning = false

    public init() {}

    /// The subagents running now, followed from the same frames.
    private(set) var subagents = ClaudeCodeSubagentTracker()

    /// Stop was sent: the reply's own subagents end with it.
    mutating func stopForegroundSubagents() {
        subagents.endForegroundCalls()
    }

    /// Decode one NDJSON line. Returns zero or more events.
    ///
    /// Unparseable or unrecognized lines yield `[]` rather than throwing: the
    /// CLI's schema grows between releases and an unknown frame is not a
    /// reason to fail a user's turn.
    public mutating func decode(line: Data) -> [ClaudeCodeStreamEvent] {
        lineMessageIds = []
        guard !line.isEmpty,
            let root = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            let type = root["type"] as? String
        else { return [] }
        lineMessageIds = Self.messageIds(root)
        subagents.note(type: type, frame: root)

        switch type {
        case "stream_event":
            guard let event = root["event"] as? [String: Any] else { return [] }
            if (root["parent_tool_use_id"] as? String ?? "").isEmpty { isTurnRunning = true }
            return decodeStreamEvent(event)

        case "user":
            return decodeToolResults(root)

        case "result":
            return decodeResult(root)

        case "rate_limit_event":
            return decodeRateLimit(root)

        case "control_request":
            guard let requestId = root["request_id"] as? String,
                let subtype = (root["request"] as? [String: Any])?["subtype"] as? String
            else { return [] }
            return [.controlRequest(requestId: requestId, subtype: subtype)]

        case "control_response":
            guard let payload = (root["response"] as? [String: Any])?["response"] as? [String: Any],
                let stillQueued = payload["still_queued"] as? [String]
            else { return [] }
            return [.interruptReceipt(stillQueued: stillQueued)]

        case "system":
            switch root["subtype"] as? String {
            case "init":
                if let id = root["session_id"] as? String { sessionId = id }
                if let model = root["model"] as? String, !model.isEmpty { initModel = model }
                if let version = root["claude_code_version"] as? String { cliVersion = version }
                isTurnRunning = true
            case "compact_boundary":
                return decodeCompactBoundary(root)
            case "background_tasks_changed":
                return Self.liveBackgroundTaskIds(root).map { [.backgroundTasks($0)] } ?? []
            case "task_notification":
                // Ambient tasks aren't the session's work, and a resumed
                // process closing an earlier process's task (`reason`) starts
                // no turn.
                guard (root["ambient"] as? Bool) != true, root["reason"] == nil else { return [] }
                return [.backgroundTaskEnded]
            default:
                break
            }
            if ClaudeCodeFastMode.isOutOfCreditsNotification(root) { return [.fastModeUnavailable] }
            return []

        // `assistant` is the assembled duplicate of the deltas we already
        // emitted. Its text is dropped (load-bearing, not an omission); only
        // its `usage` and the arguments of its tool calls are read.
        case "assistant":
            return decodeToolArguments(root) + decodeAssistantUsage(root)

        default:
            return []
        }
    }

    // MARK: - background tasks

    /// The non-ambient task ids in a `background_tasks_changed` frame, or nil
    /// when the frame has no `tasks` array. The array is the full live set,
    /// so each frame replaces the previous one; ambient entries are
    /// excluded, as Claude Code's docs ask of activity indicators.
    static func liveBackgroundTaskIds(_ root: [String: Any]) -> Set<String>? {
        guard let tasks = root["tasks"] as? [[String: Any]] else { return nil }
        return Set(
            tasks.compactMap { task -> String? in
                guard (task["ambient"] as? Bool) != true else { return nil }
                return task["task_id"] as? String
            }
        )
    }

    // MARK: - stream_event

    private mutating func decodeStreamEvent(_ event: [String: Any]) -> [ClaudeCodeStreamEvent] {
        switch event["type"] as? String {
        case "content_block_start":
            guard let block = event["content_block"] as? [String: Any],
                (block["type"] as? String) == "tool_use",
                let name = block["name"] as? String
            else { return [] }
            let callId = block["id"] as? String
            if let callId { toolNamesByCallId[callId] = name }
            return [
                .toolTrace(
                    StreamingAgentToolHint.Trace(
                        phase: "started",
                        name: name,
                        callId: callId,
                        isError: false,
                        endRun: false
                    )
                )
            ]

        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any] else { return [] }
            switch delta["type"] as? String {
            case "text_delta":
                guard let text = delta["text"] as? String, !text.isEmpty else { return [] }
                return [.text(text)]
            case "thinking_delta":
                guard let text = delta["thinking"] as? String, !text.isEmpty else { return [] }
                return [.reasoning(text)]
            // `signature_delta` (base64 thinking signature) and
            // `input_json_delta` (raw tool arguments) are deliberately dropped.
            default:
                return []
            }

        case "message_delta":
            if let delta = event["delta"] as? [String: Any],
                let stop = delta["stop_reason"] as? String
            {
                lastStopReason = stop
            }
            return []

        default:
            return []
        }
    }

    // MARK: - tool arguments

    /// What a subagent does carries the call that started it.
    private static func isMainConversation(_ root: [String: Any]) -> Bool {
        (root["parent_tool_use_id"] as? String ?? "").isEmpty
    }

    private mutating func decodeToolArguments(_ root: [String: Any]) -> [ClaudeCodeStreamEvent] {
        guard Self.isMainConversation(root),
            let blocks = (root["message"] as? [String: Any])?["content"] as? [[String: Any]]
        else { return [] }
        return blocks.compactMap { block in
            guard block["type"] as? String == "tool_use",
                let callId = block["id"] as? String, let name = block["name"] as? String,
                let input = block["input"] as? [String: Any],
                let json = try? JSONSerialization.data(withJSONObject: input, options: .osaurusCanonical)
            else { return nil }
            editedPaths[callId] = ClaudeCodeToolResults.editedPath(name: name, input: input)
            return .toolArguments(callId: callId, name: name, json: json)
        }
    }

    // MARK: - tool results

    private mutating func decodeToolResults(_ root: [String: Any]) -> [ClaudeCodeStreamEvent] {
        guard let message = root["message"] as? [String: Any],
            let blocks = message["content"] as? [[String: Any]]
        else { return [] }

        var events: [ClaudeCodeStreamEvent] = []
        let results = blocks.filter { ($0["type"] as? String) == "tool_result" }
        for block in results {
            let callId = block["tool_use_id"] as? String
            let name = callId.flatMap { toolNamesByCallId[$0] } ?? ""
            let isError = (block["is_error"] as? Bool) ?? false
            if let callId, Self.isMainConversation(root) {
                events.append(
                    .toolResult(
                        ClaudeCodeToolResults.result(
                            callId: callId,
                            name: name,
                            isError: isError,
                            content: block["content"],
                            // It doesn't say which of several it belongs to.
                            structured: results.count == 1 ? root["tool_use_result"] : nil,
                            path: editedPaths.removeValue(forKey: callId)
                        )
                    )
                )
            }
            if isError, Self.isPermissionDenial(block["content"]) {
                events.append(.toolDenied(callId: callId, name: name))
                continue
            }
            if isError, Self.isUnavailableTool(block["content"]) {
                events.append(.toolUnavailable(callId: callId, name: name))
                continue
            }
            events.append(
                .toolTrace(
                    StreamingAgentToolHint.Trace(
                        phase: "completed",
                        name: name,
                        callId: callId,
                        isError: isError,
                        endRun: false
                    )
                )
            )
        }
        return events
    }

    /// Matches the CLI's own refusal wording, current ("Permission to use
    /// Write has been denied because Claude Code is running in don't ask
    /// mode") and older ("requested permissions to use Bash, but you haven't
    /// granted it yet"). The text is only inspected, never forwarded.
    static func isPermissionDenial(_ content: Any?) -> Bool {
        guard let lowered = resultText(content)?.lowercased() else { return false }
        return (lowered.hasPrefix("permission to use ") && lowered.contains("has been denied"))
            || (lowered.contains("requested permissions to use ") && lowered.contains("haven't granted"))
    }

    /// The CLI's answer to a call naming a tool the run doesn't have:
    /// `<tool_use_error>Error: No such tool available: WebFetch</tool_use_error>`.
    static func isUnavailableTool(_ content: Any?) -> Bool {
        resultText(content)?.lowercased().contains("no such tool available") == true
    }

    private static func resultText(_ content: Any?) -> String? {
        if let string = content as? String { return string }
        if let parts = content as? [[String: Any]] {
            return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        return nil
    }

    // MARK: - result

    private mutating func decodeResult(_ root: [String: Any]) -> [ClaudeCodeStreamEvent] {
        var events: [ClaudeCodeStreamEvent] = []
        isTurnRunning = false
        lastTurnEnd = TurnEnd(
            origin: (root["origin"] as? [String: Any])?["kind"] as? String,
            messageIds: lineMessageIds,
            isEmpty: root["num_turns"] as? Int == 0
        )

        // Close out any tool activity the UI is still showing as running.
        events.append(
            .toolTrace(
                StreamingAgentToolHint.Trace(
                    phase: "completed",
                    name: "",
                    callId: nil,
                    isError: false,
                    endRun: true
                )
            )
        )

        let usage = root["usage"] as? [String: Any]
        let outputTokens = (usage?["output_tokens"] as? Int) ?? 0
        // Prefer API generation time over end-to-end CLI wall time so startup,
        // MCP work, and local tool execution do not depress the displayed
        // decode rate. Older versions only report `duration_ms`.
        let apiDurationMs =
            (root["duration_api_ms"] as? Double)
            ?? Double(root["duration_api_ms"] as? Int ?? 0)
        let wallDurationMs =
            (root["duration_ms"] as? Double)
            ?? Double(root["duration_ms"] as? Int ?? 0)
        let durationMs = apiDurationMs > 0 ? apiDurationMs : wallDurationMs
        let tps = durationMs > 0 ? Double(outputTokens) / (durationMs / 1000.0) : 0

        let stopReason = (root["stop_reason"] as? String) ?? lastStopReason
        let promptParts = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
            .compactMap { usage?[$0] as? Int }
        events.append(
            .stats(
                outputTokens: outputTokens, tokensPerSecond: tps, stopReason: stopReason,
                promptTokens: promptParts.isEmpty ? nil : promptParts.reduce(0, +))
        )

        events.append(contentsOf: resultContextUsage(root))

        if (root["is_error"] as? Bool) == true {
            let detail =
                (root["result"] as? String)
                ?? (root["api_error_status"] as? String)
                ?? (root["subtype"] as? String)
                ?? "unknown error"
            events.append(.failure(detail))
        }

        return events
    }

    // MARK: - context usage

    /// Per-step usage on a main-loop `assistant` message is accurate for
    /// input and cache tokens (Claude Code docs, "Track cost and usage").
    /// Subagent messages carry `parent_tool_use_id` and have their own
    /// context, so they are skipped.
    private mutating func decodeAssistantUsage(_ root: [String: Any]) -> [ClaudeCodeStreamEvent] {
        if let parent = root["parent_tool_use_id"] as? String, !parent.isEmpty { return [] }
        guard let message = root["message"] as? [String: Any],
            let usage = message["usage"] as? [String: Any]
        else { return [] }
        let input = Self.int(usage["input_tokens"])
        let cacheRead = Self.int(usage["cache_read_input_tokens"])
        let cacheCreation = Self.int(usage["cache_creation_input_tokens"])
        guard input != nil || cacheRead != nil || cacheCreation != nil else { return [] }

        let messageId = message["id"] as? String
        let model = (message["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? initModel
        var reading = HarnessContextUsage(
            usedTokens: (input ?? 0) + (cacheRead ?? 0) + (cacheCreation ?? 0),
            inputTokens: input ?? 0,
            cacheReadTokens: cacheRead ?? 0,
            cacheCreationTokens: cacheCreation ?? 0,
            model: model
        )
        applyWindow(to: &reading)
        if let messageId, messageId == lastContextMessageId, reading == lastContext { return [] }
        lastContextMessageId = messageId
        lastContext = reading
        return [.contextUsage(reading)]
    }

    /// After a compaction the old size is gone. When the boundary reports
    /// the compacted size, show it; otherwise the next call's usage will.
    private mutating func decodeCompactBoundary(_ root: [String: Any]) -> [ClaudeCodeStreamEvent] {
        let metadata = (root["compact_metadata"] ?? root["compactMetadata"]) as? [String: Any]
        guard let post = Self.int(metadata?["post_tokens"] ?? metadata?["postTokens"]) else { return [] }
        var reading = HarnessContextUsage(usedTokens: post, model: lastContext?.model ?? initModel)
        applyWindow(to: &reading)
        lastContext = reading
        lastContextMessageId = nil
        return [.contextUsage(reading)]
    }

    /// The `result` frame's `modelUsage` carries each model's
    /// `contextWindow`; pick the main model's and re-emit the turn's last
    /// reading with it. `result.usage` itself is summed over the turn's
    /// calls, so it is never a context size.
    private mutating func resultContextUsage(_ root: [String: Any]) -> [ClaudeCodeStreamEvent] {
        if let window = Self.contextWindow(
            modelUsage: root["modelUsage"] as? [String: Any],
            preferring: [lastContext?.model, initModel]
        ) {
            reportedWindow = window
        }
        guard var reading = lastContext else { return [] }
        applyWindow(to: &reading)
        lastContext = reading
        return [.contextUsage(reading)]
    }

    private func applyWindow(to reading: inout HarnessContextUsage) {
        if let reportedWindow {
            reading.contextWindow = reportedWindow
            reading.windowIsEstimated = false
        } else if let estimate = HarnessContextUsage.estimatedContextWindow(model: reading.model) {
            reading.contextWindow = estimate
            reading.windowIsEstimated = true
        } else {
            reading.contextWindow = nil
            reading.windowIsEstimated = false
        }
    }

    /// The main model's `contextWindow` from `modelUsage`: an exact key
    /// match first, then a key that differs only by a variant suffix, then
    /// the only entry when there is just one.
    static func contextWindow(modelUsage: [String: Any]?, preferring models: [String?]) -> Int? {
        guard let modelUsage, !modelUsage.isEmpty else { return nil }
        func window(_ key: String) -> Int? {
            guard let value = int((modelUsage[key] as? [String: Any])?["contextWindow"]), value > 0 else {
                return nil
            }
            return value
        }
        let wanted = models.compactMap { $0?.lowercased() }.filter { !$0.isEmpty }
        for model in wanted {
            if let key = modelUsage.keys.first(where: { $0.lowercased() == model }), let value = window(key) {
                return value
            }
        }
        for model in wanted {
            if let key = modelUsage.keys.first(where: {
                let lowered = $0.lowercased()
                return lowered.hasPrefix(model) || model.hasPrefix(lowered)
            }), let value = window(key) {
                return value
            }
        }
        if modelUsage.count == 1, let key = modelUsage.keys.first { return window(key) }
        return nil
    }

    private static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? Double, value.isFinite { return Int(value) }
        return nil
    }

    // MARK: - rate limit

    private func decodeRateLimit(_ root: [String: Any]) -> [ClaudeCodeStreamEvent] {
        guard let info = root["rate_limit_info"] as? [String: Any] else { return [] }
        func date(_ value: Any?) -> Date? { (value as? Double).map { Date(timeIntervalSince1970: $0) } }
        let status = (info["status"] as? String) ?? "unknown"
        // The window name is not in the Agent SDK type; the CLI sends it as
        // `rateLimitType` alongside `resetsAt`.
        let type = (info["rateLimitType"] as? String) ?? (info["rate_limit_type"] as? String)
        // Not in the Agent SDK type either: CLI 2.1.356 reports the usage of
        // each window here and leaves it out at the top level.
        let windows = (info["unifiedWindows"] as? [String: Any] ?? [:]).compactMapValues { $0 as? [String: Any] }
        let own = type.flatMap { windows[$0] }
        var events: [ClaudeCodeStreamEvent] = [
            .rateLimit(
                status: status,
                utilization: info["utilization"] as? Double ?? own?["utilization"] as? Double,
                resetsAt: date(info["resetsAt"]) ?? date(own?["resetsAt"]),
                rateLimitType: type
            )
        ]
        for (name, window) in windows.sorted(by: { $0.key < $1.key }) where name != type {
            events.append(
                .rateLimitWindow(
                    status: window["status"] as? String ?? "unknown",
                    utilization: window["utilization"] as? Double,
                    resetsAt: date(window["resetsAt"]),
                    rateLimitType: name
                )
            )
        }
        return events
    }
}
