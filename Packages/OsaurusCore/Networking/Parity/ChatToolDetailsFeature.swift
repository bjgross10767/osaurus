//
//  ChatToolDetailsFeature.swift
//  osaurus
//
//  What the agent did, for the phone: the tool calls of a turn with their
//  arguments, results and file changes, native ones (from the transcript) and
//  Claude Code's (`ChatToolTraces`) alike. `GET /chats/{id}` lists the first
//  ones of a turn (`ChatsAPI.turnObject`), `GET /chats/{id}/turns/{turn}/tool_calls`
//  any of them.
//

import Foundation

enum ChatToolDetailsFeature {
    static let feature = ParityFeature(
        flag: "chat_tool_details",
        needsMessageQueue: false,
        routes: [
            ParityRoute(.GET, "/chats/{chat}/turns/{turn}/tool_calls") { request in await page(request) }
        ]
    )

    /// Whether calls are kept and shown at all, given the features there are.
    /// While this one isn't released nothing of it is written, and turns look
    /// as they did before it.
    static func isOn(in features: [ParityFeature]) -> Bool { features.contains { $0.flag == feature.flag } }
    static var isOn: Bool { isOn(in: ParityFeatures.available) }

    static let maxPage = ChatsAPI.maxFullToolCalls
    static let maxOffset = 99_999

    /// The tool calls of one turn, native ones first.
    struct Calls {
        var native: [ToolCall] = []
        /// Results of native calls kept in turns of their own.
        var results: [String: String] = [:]
        var traced: [ChatToolCallRecord] = []

        var count: Int { native.count + traced.count }
    }

    /// For every chat `GET /chats/{id}` shows, a workspace's too.
    private static func page(_ request: ParityRequest) async -> ChatsAPI.Reply {
        func number(_ name: String, _ allowed: ClosedRange<Int>, else fallback: Int) -> Int? {
            guard let text = request.query[name] else { return fallback }
            guard !text.isEmpty, text.utf8.allSatisfy({ (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) }),
                let number = Int(text), allowed.contains(number)
            else { return nil }
            return number
        }
        guard let chat = request.ids.first.flatMap(UUID.init(uuidString:)) else {
            return ChatMessagesAPI.Refusal.invalid("The chat id must be a UUID.").reply
        }
        guard let turnId = request.ids.last.flatMap(UUID.init(uuidString:)) else {
            return ChatMessagesAPI.Refusal.invalid("The turn id must be a UUID.").reply
        }
        guard let offset = number("offset", 0 ... maxOffset, else: 0) else {
            return ChatMessagesAPI.Refusal.invalid("offset must be a whole number from 0 to \(maxOffset).").reply
        }
        guard let limit = number("limit", 1 ... maxPage, else: maxPage) else {
            return ChatMessagesAPI.Refusal.invalid("limit must be a whole number from 1 to \(maxPage).").reply
        }
        guard await ChatsAPI.listedChat(chat) != nil, let session = await ChatSessionStore.loadAsync(id: chat) else {
            return ChatMessagesAPI.Refusal.chatNotFound.reply
        }
        guard let turn = session.turns.first(where: { $0.id == turnId && ChatsAPI.isListed($0) }) else {
            return ChatMessagesAPI.Refusal(
                status: .notFound,
                code: "turn_not_found",
                message: "No turn with that id in this chat."
            ).reply
        }
        guard let mask = await ToolDetailMask.load(agentId: session.agentId ?? Agent.defaultId) else {
            return ChatMessagesAPI.Refusal.secretsUnreadable.reply
        }
        let range = offset ..< offset + limit
        let native = turn.toolCalls ?? []
        let traced = await ChatToolTraces.shared.calls(
            in: chat,
            turns: [turnId],
            detailed: tracedRange(range, after: native.count),
            mask: mask
        )
        let calls = Calls(
            native: native,
            results: ChatsAPI.toolResults(in: session.turns),
            traced: traced[turnId] ?? []
        )
        return .json([
            "tool_calls": objects(calls, in: range, of: turn, full: true, mask: mask),
            "tool_calls_total": calls.count,
        ])
    }

    /// The part of `range` that is behind a turn's native calls.
    static func tracedRange(_ range: Range<Int>, after native: Int) -> Range<Int> {
        max(0, range.lowerBound - native) ..< max(0, range.upperBound - native)
    }

    // MARK: - Shapes

    /// The calls at `range` of all the turn has. `traced` are masked already.
    static func objects(
        _ calls: Calls,
        in range: Range<Int>,
        of turn: ChatTurnData,
        full: Bool,
        mask: ToolDetailMask
    ) -> [[String: Any]] {
        range.clamped(to: 0 ..< calls.count).map { index in
            index < calls.native.count
                ? object(calls.native[index], in: turn, results: calls.results, full: full, mask: mask)
                : object(calls.traced[index - calls.native.count], full: full)
        }
    }

    private static func object(
        _ call: ToolCall,
        in turn: ChatTurnData,
        results: [String: String],
        full: Bool,
        mask: ToolDetailMask
    ) -> [String: Any] {
        let result = turn.toolResults[call.id] ?? results[call.id]
        let status = result.map { ToolEnvelope.isError($0) ? "error" : "ok" } ?? "pending"
        var object: [String: Any] = ["id": call.id, "name": call.function.name, "status": status]
        guard full else { return object }
        let arguments = ChatsAPI.shownArguments(call.function.arguments, mask: mask)
        let output = result.map { ChatsAPI.shownResult($0, mask: mask) }
        object["arguments"] = arguments.text
        object["output"] = ChatMessagesAPI.orNull(output?.text)
        object["truncated"] = arguments.truncated || output?.truncated == true
        guard isOn else { return object }
        let duration = turn.toolCallDurations[call.id].flatMap { $0.isFinite ? Int(($0 * 1000).rounded()) : nil }
        object["duration_ms"] = ChatMessagesAPI.orNull(duration)
        return object
    }

    private static func object(_ call: ChatToolCallRecord, full: Bool) -> [String: Any] {
        var object: [String: Any] = ["id": call.id, "name": call.name, "status": call.status.rawValue]
        guard full else { return object }
        let details = call.details
        let arguments = details.arguments.map { ChatsAPI.cappedText(SyncHostPaths.relativeToDataFolder($0)) }
        let output = details.output.map { ChatsAPI.cappedText(SyncHostPaths.toolResult($0)) }
        object["arguments"] = ChatMessagesAPI.orNull(arguments?.text)
        object["output"] = ChatMessagesAPI.orNull(output?.text)
        object["truncated"] = details.truncated || arguments?.truncated == true || output?.truncated == true
        object["duration_ms"] = ChatMessagesAPI.orNull(call.durationMs)
        if let changes = details.changes {
            object["changes"] = changes.map { Self.object($0, maxDiffBytes: ChatToolTraces.maxDiffBytes) }
        }
        return object
    }

    static func object(_ change: ChatToolCallRecord.Change, maxDiffBytes: Int) -> [String: Any] {
        let diff = change.diff.map { ChatsAPI.cappedText(SyncHostPaths.relativeToDataFolder($0), to: maxDiffBytes) }
        return [
            "path": SyncHostPaths.relativeToDataFolder(change.path),
            "kind": change.isNew ? "created" : "modified",
            "added": ChatMessagesAPI.orNull(change.added),
            "removed": ChatMessagesAPI.orNull(change.removed),
            "diff": ChatMessagesAPI.orNull(diff?.text),
            "truncated": change.truncated || diff?.truncated == true,
        ]
    }
}
