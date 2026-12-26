// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
@Suite("Parity export", .serialized)
struct ChatExportFeatureTests {
    private static func chat(_ title: String = "Trip: \"plan\"") -> ChatSessionData {
        var reply = ChatTurnData(role: .assistant, content: "Here it is")
        reply.thinking = "private reasoning"
        reply.toolCalls = [
            ToolCall(id: "c1", type: "function", function: .init(name: "web_fetch", arguments: #"{"k":"argument-1"}"#))
        ]
        var result = ChatTurnData(role: .tool, content: "result-1")
        result.toolCallId = "c1"
        return ChatSessionData(title: title, turns: [ChatTurnData(role: .user, content: "hello"), reply, result])
    }

    @Test func isTheMacsOwnMarkdownAsAFile() async throws {
        try await ChatHistoryTestStorage.run {
            try ConversationStores.current.open()
            let chat = Self.chat()
            try ConversationStores.current.saveSession(chat)
            let reply = await ChatExportFeature.export(chat.id)
            let stored = try #require(await ChatSessionStore.loadAsync(id: chat.id))
            let text = String(decoding: reply.body, as: UTF8.self)
            #expect(reply.status == .ok && reply.contentType == "text/markdown; charset=utf-8")
            #expect(text == ChatSessionExporter.markdown(for: stored))
            #expect(text.contains("argument-1") && text.contains("result-1") && !text.contains("private reasoning"))
            #expect(reply.filename == "Trip_ _plan_.md")

            let server = try await startChatsRouteTestServer(validator: .forAlice(), trustLoopback: true)
            defer { Task { await server.shutdown() } }
            let path = "/chats/\(chat.id.uuidString)/export"
            let owner = try ChatsAPIRouteTests.ownerKey()
            var request = URLRequest(url: try #require(URL(string: "http://\(server.host):\(server.port)\(path)")))
            for (name, value) in owner { request.setValue(value, forHTTPHeaderField: name) }
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 200 && data == reply.body)
            #expect(
                http.value(forHTTPHeaderField: "Content-Disposition")?.contains(#"filename="Trip___plan_.md""#) == true
            )
            #expect(http.value(forHTTPHeaderField: "Cache-Control") == "no-store")
            let unknown = "/chats/\(UUID().uuidString)/export"
            let missing = try await ChatsAPIRouteTests.send(server, "GET", unknown, headers: owner)
            #expect(missing.status == 404 && missing.text.contains("chat_not_found"))

            let rows = InsightsService.shared.logs.filter { $0.path.contains(chat.id.uuidString) }
            #expect(!rows.isEmpty)
            for row in rows { #expect(!"\(row)".contains("argument-1") && !"\(row)".contains("Here it is")) }
        }
    }

    @Test func refusesOneThatIsTooLarge() async throws {
        try await ChatHistoryTestStorage.run {
            try ConversationStores.current.open()
            let chat = Self.chat()
            try ConversationStores.current.saveSession(chat)
            let size = await ChatExportFeature.export(chat.id).body.count
            #expect(await ChatExportFeature.export(chat.id, maxBytes: size).status == .ok)
            for limit in [size - 1, 5] {
                let refused = PhoneChat.Answer(await ChatExportFeature.export(chat.id, maxBytes: limit))
                #expect(refused.status == 413 && refused.code == "export_too_large")
            }
        }
    }

    @Test func namesTheFileSafely() {
        #expect(ChatExportFeature.filename(for: "../a/b\r\nc") == "_a_b__c.md")
        #expect(ChatExportFeature.filename(for: "  ") == "chat.md")
        #expect(ChatExportFeature.filename(for: String(repeating: "x", count: 99)).count == 63)
    }
}
