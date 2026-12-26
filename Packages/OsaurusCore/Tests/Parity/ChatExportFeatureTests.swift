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

    @Test func isTheMacsMarkdownAsAFile() async throws {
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

    /// Everything `detail=full` keeps back, end to end.
    @Test func leavesOutWhatThePhoneMayNotHave() async throws {
        try await ChatHistoryTestStorage.run {
            try await CredentialStore.$taskLocalStore.withValue(CredentialStore.makeIsolated()) {
                try ConversationStores.current.open()
                let agent = Agent(name: "Exporter", autonomousExec: AutonomousExecConfig(enabled: true))
                AgentManager.shared.add(agent)
                let secret = "tok-very-secret"
                CredentialStore.current.save("TOKEN", scope: .agent(agent.id), value: secret, origin: .user)
                let inData = OsaurusPaths.root().appendingPathComponent("generated-images/x.png").path
                func call(_ id: String, _ arguments: String) -> ToolCall {
                    ToolCall(id: id, type: "function", function: .init(name: "shell", arguments: arguments))
                }
                func result(_ id: String, _ text: String) -> ChatTurnData {
                    var turn = ChatTurnData(role: .tool, content: text)
                    turn.toolCallId = id
                    return turn
                }
                var first = ChatTurnData(role: .assistant, content: "Saved \(secret) in \(inData)")
                first.toolCalls = [call("a", "curl \(secret) \(inData)"), call("b", "b")]
                var many = ChatTurnData(role: .assistant, content: "")
                many.toolCalls = (0 ... ChatsAPI.maxFullToolCalls).map { call("m\($0)", "arguments-\($0)-") }
                var file = ChatTurnData(role: .user, content: "read this")
                file.attachments = [
                    Attachment(kind: .document(filename: "/Users/someone/notes.txt", content: "x", fileSize: 1))
                ]
                let long = String(repeating: "x", count: ChatsAPI.maxFullTextBytes) + "past-the-end"
                let turns = [
                    ChatTurnData(role: .system, content: "system words"), file, first,
                    result("a", "printed \(secret) at \(inData)"), result("b", long), many,
                    result("m0", "kept-result"), result("m\(ChatsAPI.maxFullToolCalls)", "dropped-result"),
                ]
                let chat = ChatSessionData(title: "About \(secret)", turns: turns, agentId: agent.id)
                try ConversationStores.current.saveSession(chat)

                let reply = await ChatExportFeature.export(chat.id)
                let text = String(decoding: reply.body, as: UTF8.self)
                #expect(reply.status == .ok)
                #expect(!text.contains(secret) && reply.filename?.contains(secret) == false)
                #expect(text.contains("curl [REDACTED:TOKEN]") && text.contains("printed [REDACTED:TOKEN]"))
                #expect(!text.contains(OsaurusPaths.root().path) && text.contains("/generated-images/x.png"))
                #expect(!text.contains("system words") && !text.contains("## System"))
                #expect(!text.contains("past-the-end") && text.contains("x [cut]"))
                #expect(text.contains("notes.txt") && !text.contains("someone"))
                #expect(text.contains("arguments-49-") && !text.contains("arguments-50-"))
                #expect(text.contains("kept-result") && !text.contains("dropped-result"))
                #expect(text.contains("1 more tool calls are not in this export"))
                // The Mac's own export is as it was.
                let stored = try #require(await ChatSessionStore.loadAsync(id: chat.id))
                let own = ChatSessionExporter.markdown(for: stored)
                #expect(own.contains(secret) && own.contains("system words") && own.contains("past-the-end"))
                _ = await AgentManager.shared.delete(id: agent.id)
            }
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
