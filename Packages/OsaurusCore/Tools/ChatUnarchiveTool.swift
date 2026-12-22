//
//  ChatUnarchiveTool.swift
//  osaurus
//
//  `chat_unarchive`: bring an archived chat back, by title or id. Only
//  archived chats are matched. Clears the archive flag set by
//  `chat_archive` or the sidebar.
//

import Foundation

public final class ChatUnarchiveTool: OsaurusTool, PermissionedTool, @unchecked Sendable {
    public static let toolName = ChatRelayPolicy.unarchiveToolName

    public let name = ChatUnarchiveTool.toolName
    public let description =
        "Unarchive a chat, by its title or id. Only archived chats are matched (see `chat_list` with "
        + "`archived: \"only\"`). An unarchived chat is back in the sidebar and can be messaged with "
        + "`chat_send` again. If a title matches more than one chat nothing changes; retry with the id."

    public let parameters: JSONValue? = ChatArchiveToggle.parameters(
        toDescription: "Title or id of the archived chat to bring back."
    )

    var requirements: [String] { [] }
    var defaultPermissionPolicy: ToolPermissionPolicy {
        ChatRelayPolicy.allAgentsEnabled ? .auto : .ask
    }

    private let backendOverride: (any ChatRelayToolBackend)?

    public init() { self.backendOverride = nil }

    init(backend: any ChatRelayToolBackend) { self.backendOverride = backend }

    public func execute(argumentsJSON: String) async throws -> String {
        await ChatArchiveToggle.run(
            self,
            argumentsJSON: argumentsJSON,
            archive: false,
            backend: { [self] in self.backendOverride ?? LiveChatRelayToolBackend() }
        )
    }
}
