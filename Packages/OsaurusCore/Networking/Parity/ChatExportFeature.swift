//
//  ChatExportFeature.swift
//  osaurus
//
//  `GET /chats/{id}/export`: the Mac's own Markdown export with its default
//  options, for the phone's share sheet. As on the Mac, the tool calls of
//  native chats are in it with their arguments and results unmasked; what a
//  Claude Code chat's own tools did is not.
//

import Foundation

enum ChatExportFeature {
    static let maxBytes = 10 * 1024 * 1024

    static let feature = ParityFeature(
        flag: "chat_export",
        routes: [.chat(.GET, "export") { chat, _ in await export(chat.id) }]
    )

    static func export(_ id: UUID, maxBytes: Int = maxBytes) async -> ChatsAPI.Reply {
        guard let chat = await ChatSessionStore.loadAsync(id: id) else {
            return ChatMessagesAPI.Refusal.chatNotFound.reply
        }
        let tooLarge = ChatMessagesAPI.Refusal(
            status: .payloadTooLarge,
            code: "export_too_large",
            message: "The export would be larger than \(maxBytes) bytes. Export the chat on the Mac."
        ).reply
        // Before it is put together, which keeps the main thread busy.
        guard size(of: chat) <= maxBytes else { return tooLarge }
        let body = Data(await ChatSessionExporter.markdown(for: chat).utf8)
        guard body.count <= maxBytes else { return tooLarge }
        return ChatsAPI.Reply(
            status: .ok,
            contentType: "text/markdown; charset=utf-8",
            body: body,
            filename: filename(for: chat.title)
        )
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
