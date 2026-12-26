//
//  ChatExportFeature.swift
//  osaurus
//
//  `GET /chats/{id}/export`: the chat in the Mac's Markdown form, for the
//  phone's share sheet. What is in it is what `GET /chats/{id}?detail=full`
//  shows: no system turns, the agent's secrets masked, no paths into the
//  data folder, long tool texts cut. The Mac's own export is not changed.
//

import Foundation

enum ChatExportFeature {
    static let maxBytes = 10 * 1024 * 1024

    static let feature = ParityFeature(
        flag: "chat_export",
        needsMessageQueue: false,
        routes: [.chat(.GET, "export") { chat, _ in await export(chat.id) }]
    )

    static func export(_ id: UUID, maxBytes: Int = maxBytes) async -> ChatsAPI.Reply {
        guard let stored = await ChatSessionStore.loadAsync(id: id) else {
            return ChatMessagesAPI.Refusal.chatNotFound.reply
        }
        let tooLarge = ChatMessagesAPI.Refusal(
            status: .payloadTooLarge,
            code: "export_too_large",
            message: "The export would be larger than \(maxBytes) bytes. Export the chat on the Mac."
        ).reply
        // Before the masking, which takes long on a huge chat.
        guard roughSize(of: stored) <= maxBytes else { return tooLarge }
        guard let mask = await ToolDetailMask.load(agentId: stored.agentId ?? Agent.defaultId) else {
            return ChatMessagesAPI.Refusal.secretsUnreadable.reply
        }
        // Off the main thread, whoever asks.
        let chat = await Task.detached(priority: .userInitiated) { shown(stored, mask: mask) }.value
        // Before it is put together, which keeps the main thread busy.
        guard size(of: chat) <= maxBytes else { return tooLarge }
        // Once more, for what only the Markdown has: the agent's name.
        let markdown = await ChatSessionExporter.markdown(for: chat)
        let body = await Task.detached(priority: .userInitiated) { Data(mask.mask(markdown).utf8) }.value
        guard body.count <= maxBytes else { return tooLarge }
        return ChatsAPI.Reply(
            status: .ok,
            contentType: "text/markdown; charset=utf-8",
            body: body,
            filename: filename(for: chat.title)
        )
    }

    /// `chat` as the phone may have it. Secrets are masked in every text: this
    /// is made to be passed on.
    static func shown(_ chat: ChatSessionData, mask: ToolDetailMask) -> ChatSessionData {
        var shown = chat
        shown.title = mask.mask(chat.title)
        shown.turns = []
        // The calls of the last assistant turn that are left out.
        var dropped: Set<String> = []
        for var turn in chat.turns where turn.role != .system {
            if turn.role == .tool {
                if let id = turn.toolCallId, dropped.contains(id) { continue }
                turn.content = marked(ChatsAPI.shownResult(turn.content, mask: mask))
            } else {
                turn.content = SyncHostPaths.syncedContent(
                    mask.mask(turn.content),
                    role: turn.role
                )
            }
            if turn.role == .assistant {
                let calls = turn.toolCalls ?? []
                let left = calls.dropFirst(ChatsAPI.maxFullToolCalls)
                dropped = Set(left.map(\.id))
                turn.toolCalls = calls.prefix(ChatsAPI.maxFullToolCalls).map { call in
                    ToolCall(
                        id: call.id,
                        type: call.type,
                        function: .init(
                            name: call.function.name,
                            arguments: marked(ChatsAPI.shownArguments(call.function.arguments, mask: mask))
                        )
                    )
                }
                if !left.isEmpty { turn.content += "\n\n[\(left.count) more tool calls are not in this export]" }
            }
            turn.attachments = turn.attachments.map { named($0, mask: mask) }
            shown.turns.append(turn)
        }
        return shown
    }

    private static func marked(_ capped: (text: String, truncated: Bool)) -> String {
        capped.truncated ? capped.text + " [cut]" : capped.text
    }

    /// The export only names an attachment; an imported one's name can be a
    /// path. Masked before the folder is cut off, which could cut a secret.
    private static func named(_ attachment: Attachment, mask: ToolDetailMask) -> Attachment {
        guard let filename = attachment.filename else { return attachment }
        let name = (mask.mask(filename) as NSString).lastPathComponent
        guard name != filename else { return attachment }
        if attachment.isAudio { return Attachment(kind: .audio(Data(), format: "", filename: name)) }
        if attachment.isDocument { return Attachment(kind: .document(filename: name, content: "", fileSize: 0)) }
        return Attachment(kind: .video(Data(), filename: name))
    }

    /// What the texts of `shown` take before anything is masked.
    private static func roughSize(of chat: ChatSessionData) -> Int {
        var (size, dropped) = (0, Set<String>())
        for turn in chat.turns where turn.role != .system {
            if turn.role == .tool {
                if let id = turn.toolCallId, dropped.contains(id) { continue }
                size += min(turn.content.utf8.count, ChatsAPI.maxFullTextBytes)
                continue
            }
            size += turn.content.utf8.count
            guard turn.role == .assistant else { continue }
            let calls = turn.toolCalls ?? []
            dropped = Set(calls.dropFirst(ChatsAPI.maxFullToolCalls).map(\.id))
            for call in calls.prefix(ChatsAPI.maxFullToolCalls) {
                size += min(call.function.arguments.utf8.count, ChatsAPI.maxFullTextBytes)
            }
        }
        return size
    }

    /// At most what the export's texts and tool calls take.
    private static func size(of chat: ChatSessionData) -> Int {
        chat.turns.reduce(0) { sum, turn in
            sum + turn.content.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count
                + (turn.toolCalls ?? []).reduce(0) { $0 + $1.function.arguments.utf8.count }
        }
    }

    static func filename(for title: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        let name = title.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return (name.isEmpty ? "chat" : String(name.prefix(60))) + ".md"
    }
}
