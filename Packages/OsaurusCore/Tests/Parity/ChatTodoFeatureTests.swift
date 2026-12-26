// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
@Suite("Parity todo", .serialized)
struct ChatTodoFeatureTests {
    private static let accepted = ToolEnvelope.success(tool: "todo", text: "ok")
    private static let refused = ToolEnvelope.failure(kind: .invalidArgs, message: "no", tool: "todo")

    private static func call(_ markdown: String, id: String = "call_1") throws -> ToolCall {
        let arguments = String(
            decoding: try JSONSerialization.data(withJSONObject: ["markdown": markdown]),
            as: UTF8.self
        )
        return ToolCall(id: id, type: "function", function: .init(name: "todo", arguments: arguments))
    }

    /// An assistant turn that calls `todo`, and the tool's answer.
    private static func turns(_ markdown: String, result: String? = accepted, at: Date = Date()) throws
        -> [ChatTurnData]
    {
        var assistant = ChatTurnData(role: .assistant, content: "")
        assistant.toolCalls = [try call(markdown)]
        guard let result else { return [assistant] }
        var tool = ChatTurnData(role: .tool, content: result)
        tool.toolCallId = "call_1"
        tool.createdAt = at
        return [assistant, tool]
    }

    private static func texts(_ list: ChatTodoFeature.List?) -> [String]? { list?.items.map(\.text) }

    @Test func isTheLastListTheToolAccepted() throws {
        let at = Date(timeIntervalSince1970: 1_000)
        // Both calls have the same id, as local models number them.
        let first = try Self.turns("- [ ] old", at: at)
        let second = try Self.turns("- [x] new\n- [ ] next", at: at + 60)
        let list = ChatTodoFeature.list(in: first + second)
        #expect(Self.texts(list) == ["new", "next"] && list?.updatedAt == at + 60)
        #expect(Self.texts(ChatTodoFeature.list(in: first)) == ["old"], "removing turns brings the earlier one back")
        for result in [Self.refused, nil] {
            let failed = try Self.turns("- [ ] never", result: result)
            #expect(Self.texts(ChatTodoFeature.list(in: failed)) == nil)
        }
        let tried =
            try first + [ChatTurnData(role: .user, content: "go on")] + Self.turns("nothing", result: Self.refused)
        #expect(Self.texts(ChatTodoFeature.list(in: tried)) == ["old"])
        #expect(ChatTodoFeature.list(in: [ChatTurnData]()) == nil)
    }

    @Test func cutsLongListsAndMasksSecrets() throws {
        let secret = "sk-very-secret-value"
        let items = (0 ..< 101).map { AgentTodoItem(id: "x", text: "step \($0)", isDone: $0 == 0) }
        let long = try #require(
            ChatTodoFeature.object(.init(items: items), mask: .none) as? [String: Any]
        )
        let rows = try #require(long["items"] as? [[String: Any]])
        #expect(rows.count == 100 && long["truncated"] as? Bool == true && long["updated_at"] is NSNull)
        #expect(rows[0]["status"] as? String == "completed" && rows[1]["status"] as? String == "pending")
        #expect(rows.compactMap { $0["id"] as? String } == (1 ... 100).map(String.init))

        // Cut first, half of the secret would be left.
        let text = String(repeating: "a", count: 490) + secret
        let item = AgentTodoItem(id: "x", text: text, isDone: false)
        let masked = try #require(
            ChatTodoFeature.object(.init(items: [item]), mask: .init(secrets: ["TOKEN": secret])) as? [String: Any]
        )
        let shown = try #require((masked["items"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(shown.count == 500 && !shown.contains("sk-") && masked["truncated"] as? Bool == true)
    }

    @Test func aStoredChatShowsItsList() async throws {
        try await ChatHistoryTestStorage.run {
            try ConversationStores.current.open()
            let with = ChatSessionData(title: "With", turns: try Self.turns("- [ ] one"))
            let without = ChatSessionData(title: "Without", turns: [ChatTurnData(role: .user, content: "hi")])
            for chat in [with, without] { try ConversationStores.current.saveSession(chat) }
            for detail in ["default", "full"] {
                func todo(_ chat: ChatSessionData) async -> Any? {
                    let route = ChatsAPI.Route.detail(chat.id)
                    let reply = await ChatsAPI.respond(to: route, query: ["detail": detail], body: Data())
                    return PhoneChat.Answer(reply).object["todo"]
                }
                let list = try #require(await todo(with) as? [String: Any])
                #expect((list["items"] as? [[String: Any]])?.first?["text"] as? String == "one")
                #expect(list["updated_at"] is String && list["truncated"] as? Bool == false)
                #expect(await todo(without) is NSNull)
            }
        }
    }

    @Test func aStreamOfAClosedChatBeginsWithItsList() async throws {
        try await PhoneChat.run {
            let chat = ChatSessionData(title: "Closed", turns: try Self.turns("- [x] one"))
            ChatSessionsManager.shared.save(chat)
            let (hub, receiver) = (ChatEventHub.shared, EventRecorder())
            let listed = try #require(await ChatMessagesAPI.chat(chat.id))
            let token = try #require(hub.reserve(chat.id))
            await ChatEventWatcher.shared.follow(listed, token: token, receiver: receiver, lastEventId: nil)
            await hub.drain()
            let list = receiver.events.first?.data["todo"] as? [String: Any]
            #expect((list?["items"] as? [[String: Any]])?.first?["status"] as? String == "completed")
            hub.leave(chat.id, token: token)
            ChatEventWatcher.shared.chatDeleted(chat.id)
        }
    }

    /// A followed list is looked at ten times a second, on the main thread.
    @Test func isMaskedOnceAndOffTheMainThread() async throws {
        try await ChatHistoryTestStorage.run {
            let chat = ChatSessionData(title: "List", turns: try Self.turns("- [ ] use secret-one and secret-two"))
            let lists = ChatTodoLists()
            @MainActor func shown(_ secrets: ToolSecrets) -> String {
                ChatEventHub.json(lists.fields(chat, secrets: secrets))
            }
            let one = ToolSecrets(values: ["K": "secret-one"])
            let masks = await Masks.during {
                await lists.prepare(chat, secrets: one)
                for _ in 0 ..< 3 { #expect(shown(one).contains("use [REDACTED:K] and secret-two")) }
                await lists.prepare(chat, secrets: one)
            }
            #expect(masks == [false])
            // Other secrets: nothing until it is masked with them.
            let two = ToolSecrets(values: ["K": "secret-two"])
            #expect(shown(two) == "{}")
            try await waitUntil { shown(two).contains("use secret-one and [REDACTED:K]") }
            #expect(shown(ToolSecrets(isComplete: false)) == "{}")
        }
    }

    /// The Mac is locked when the phone opens the stream.
    @Test func aStreamLeavesTheListOutWhileASecretCannotBeRead() async throws {
        try await PhoneChat.run {
            try await CredentialStore.$taskLocalStore.withValue(CredentialStore.makeIsolated()) {
                let store = CredentialStore.current
                store.save("PW", scope: .global, value: "stored-password", origin: .user)
                store.failsSecretReadsForTesting = true
                let chat = ChatSessionData(title: "Closed", turns: try Self.turns("- [ ] log in with stored-password"))
                ChatSessionsManager.shared.save(chat)
                let (hub, receiver) = (ChatEventHub.shared, EventRecorder())
                let listed = try #require(await ChatMessagesAPI.chat(chat.id))
                let token = try #require(hub.reserve(chat.id))
                await ChatEventWatcher.shared.follow(listed, token: token, receiver: receiver, lastEventId: nil)
                ChatEventWatcher.shared.sample(chat.id)
                await hub.drain()
                let state = try #require(receiver.events.first)
                #expect(state.name == "state" && state.data["todo"] == nil)
                #expect(!receiver.raw.joined().contains("stored-password"))
                // Unlocked: sent without anyone asking.
                store.failsSecretReadsForTesting = false
                try await waitUntil(timeout: .seconds(60)) { receiver.events.contains { $0.name == "todo" } }
                #expect(receiver.raw.last?.contains("log in with [REDACTED:PW]") == true)
                #expect(!receiver.raw.joined().contains("stored-password"))
                hub.leave(chat.id, token: token)
                ChatEventWatcher.shared.chatDeleted(chat.id)
            }
        }
    }

    @Test func aSecretStoredWhileSomeoneFollowsIsMasked() async throws {
        try await PhoneChat.run {
            try await CredentialStore.$taskLocalStore.withValue(CredentialStore.makeIsolated()) {
                let chat = ChatSessionData(title: "Closed", turns: try Self.turns("- [ ] use brand-new-secret"))
                ChatSessionsManager.shared.save(chat)
                let (hub, receiver) = (ChatEventHub.shared, EventRecorder())
                let listed = try #require(await ChatMessagesAPI.chat(chat.id))
                let token = try #require(hub.reserve(chat.id))
                await ChatEventWatcher.shared.follow(listed, token: token, receiver: receiver, lastEventId: nil)
                await hub.drain()
                #expect(receiver.raw.first?.contains("brand-new-secret") == true)
                CredentialStore.current.save("NEW", scope: .global, value: "brand-new-secret", origin: .user)
                try await waitUntil { receiver.events.contains { $0.name == "todo" } }
                #expect(receiver.raw.last?.contains("use [REDACTED:NEW]") == true, "\(receiver.raw)")
                hub.leave(chat.id, token: token)
                ChatEventWatcher.shared.chatDeleted(chat.id)
            }
        }
    }

    @Test func aClaudeCodeChatHasNone() async throws {
        try await ChatHistoryTestStorage.run {
            var agent = Agent(name: "Coder", autonomousExec: AutonomousExecConfig(enabled: false))
            agent.runtime = .harness(UUID())
            AgentManager.shared.add(agent)
            try #require(AgentManager.shared.effectiveHarness(for: agent.id) != nil)
            var chat = ChatSessionData(title: "Coder", turns: try Self.turns("- [ ] one"))
            #expect(await ChatTodoLists.shared.load(chat) != nil)
            chat.agentId = agent.id
            #expect(await ChatTodoLists.shared.load(chat) == nil && ChatTodoLists.shared.current(chat) == nil)
            _ = await AgentManager.shared.delete(id: agent.id)
        }
    }

    @Test func aNewListIsAnEventAndATruncatedOneGoesBack() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let (hub, receiver) = (ChatEventHub.shared, EventRecorder())
            let session = try #require(await ChatMessagesAPI.chat(chat.id))
            let token = try #require(hub.reserve(chat.id))
            await ChatEventWatcher.shared.follow(session, token: token, receiver: receiver, lastEventId: nil)
            await hub.drain()
            #expect(receiver.events.first?.data["todo"] is NSNull)

            let turn = ChatTurn(role: .assistant, content: "")
            turn.toolCalls = [try Self.call("- [ ] one")]
            chat.session.turns.append(turn)
            ChatEventWatcher.shared.sample(chat.id)
            await hub.drain()
            #expect(!receiver.events.contains { $0.name == "todo" }, "the tool has not answered")
            turn.toolResults = ["call_1": Self.accepted]
            try await waitUntil { receiver.events.contains { $0.name == "todo" } }
            let list = receiver.events.last { $0.name == "todo" }?.data["todo"] as? [String: Any]
            #expect((list?["items"] as? [[String: Any]])?.first?["text"] as? String == "one")

            chat.session.turns.removeLast()
            try await waitUntil { receiver.events.last { $0.name == "todo" }?.data["todo"] is NSNull }
            hub.leave(chat.id, token: token)
            ChatEventWatcher.shared.chatDeleted(chat.id)
        }
    }
}
