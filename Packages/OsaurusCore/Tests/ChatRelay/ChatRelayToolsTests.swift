//
//  ChatRelayToolsTests.swift
//  osaurusTests
//
//  `chat_list` / `chat_send`: argument validation, ambiguity, where the sender
//  comes from, refusal without a chat context, the external deny list, and
//  the global setting that decides who gets the tools.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
private final class FakeRelayBackend: ChatRelayToolBackend {
    struct Sent: Equatable {
        let from: UUID
        let fromTitle: String
        let to: UUID
        let body: String
        let inReplyTo: UUID?
    }

    struct Held: Equatable {
        let messageId: UUID
        let chatId: UUID
        let note: String?
    }

    var stored: [ChatRelayChatInfo]
    var sent: [Sent] = []
    var held: [Held] = []
    /// Message id -> the chat that sent it, for messages a hold may name.
    var pending: [UUID: UUID] = [:]
    var senderTitle: String? = "Sender chat"

    init(_ stored: [ChatRelayChatInfo]) { self.stored = stored }

    func chats() -> [ChatRelayChatInfo] { stored }
    func title(of chatId: UUID) -> String? { senderTitle }

    func send(
        fromChatId: UUID,
        fromTitle: String,
        toChatId: UUID,
        body: String,
        inReplyTo: UUID?
    ) throws -> ChatRelayMessage {
        sent.append(
            Sent(from: fromChatId, fromTitle: fromTitle, to: toChatId, body: body, inReplyTo: inReplyTo)
        )
        return ChatRelayMessage(
            fromChatId: fromChatId,
            fromTitle: fromTitle,
            toChatId: toChatId,
            body: body,
            inReplyTo: inReplyTo
        )
    }

    func hold(messageId: UUID, chatId: UUID, note: String?) throws -> ChatRelayMessage {
        guard let from = pending[messageId] else { throw ChatRelayHoldError.notPending(messageId) }
        held.append(Held(messageId: messageId, chatId: chatId, note: note))
        let now = Date()
        return ChatRelayMessage(
            id: messageId,
            fromChatId: from,
            fromTitle: "Sender",
            toChatId: chatId,
            body: "hi",
            hold: ChatRelayHold(heldAt: now, note: note, deadline: now.addingTimeInterval(24 * 3600))
        )
    }
}

private func chat(
    _ title: String,
    daysAgo: Double = 0,
    open: Bool = false,
    harness: Bool = false
) -> ChatRelayChatInfo {
    ChatRelayChatInfo(
        id: UUID(),
        title: title,
        lastActive: Date(timeIntervalSince1970: 1_800_000_000 - daysAgo * 86_400),
        isOpen: open,
        isHarnessAgent: harness
    )
}

private func object(_ json: String) throws -> [String: Any] {
    let data = try #require(json.data(using: .utf8))
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

/// Runs `body` as a native chat turn in `chatId`.
private func asNativeChat<T>(
    _ chatId: UUID,
    isolation: isolated (any Actor)? = #isolation,
    _ body: () async throws -> T
) async rethrows -> T {
    try await ChatExecutionContext.$currentSessionId.withValue(chatId.uuidString) {
        try await body()
    }
}

/// Runs `body` as a harness bridge call for `chatId`, the way
/// `HTTPHandler.executeBridgeCall` binds it.
private func asHarnessChat<T>(
    _ chatId: UUID,
    isolation: isolated (any Actor)? = #isolation,
    _ body: () async throws -> T
) async rethrows -> T {
    try await ChatExecutionContext.$harnessChatId.withValue(chatId) {
        try await ChatExecutionContext.$currentSessionId.withValue(chatId.uuidString) {
            try await ChatExecutionContext.$isExternalSurface.withValue(true) {
                try await body()
            }
        }
    }
}

@Suite(.serialized)
@MainActor
struct ChatRelayToolsTests {

    // MARK: - Arguments

    @Test func sendValidatesItsArguments() async throws {
        let me = UUID()
        let backend = FakeRelayBackend([chat("Docs")])
        let tool = ChatSendTool(backend: backend)

        try await asNativeChat(me) {
            for json in [
                "{}",
                #"{"to":"Docs"}"#,
                #"{"message":"hi"}"#,
                #"{"to":"   ","message":"hi"}"#,
                #"{"to":"Docs","message":""}"#,
                #"{"to":"Docs","message":"hi","in_reply_to":"not-a-uuid"}"#,
                #"{"to":42,"message":"hi"}"#,
                "not json",
            ] {
                let result = try await tool.execute(argumentsJSON: json)
                #expect(ToolEnvelope.isError(result), "expected a failure for \(json)")
            }
        }
        #expect(backend.sent.isEmpty)
    }

    @Test func listValidatesLimit() async throws {
        let backend = FakeRelayBackend([chat("A")])
        let tool = ChatListTool(backend: backend)
        try await asNativeChat(UUID()) {
            for json in [#"{"limit":0}"#, #"{"limit":"many"}"#, #"{"query":5}"#] {
                let result = try await tool.execute(argumentsJSON: json)
                #expect(ToolEnvelope.isError(result), "expected a failure for \(json)")
            }
        }
    }

    @Test func parametersDeclareRequiredAndRejectExtraProperties() throws {
        let send = try #require(ChatSendTool().parameters)
        let schema = try #require(send.anyValue as? [String: Any])
        #expect(schema["additionalProperties"] as? Bool == false)
        #expect((schema["required"] as? [String]).map(Set.init) == ["to", "message"])
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(properties["from"] == nil && properties["from_chat_id"] == nil)
    }

    // MARK: - chat_list

    @Test func listSortsByActivityFiltersAndLeavesOutTheCaller() async throws {
        let me = chat("Mine")
        let older = chat("Release notes", daysAgo: 5)
        let newer = chat("release plan", daysAgo: 1, open: true, harness: true)
        let other = chat("Groceries", daysAgo: 2)
        let backend = FakeRelayBackend([older, me, other, newer])
        let tool = ChatListTool(backend: backend)

        let all = try await asNativeChat(me.id) {
            try object(try await tool.execute(argumentsJSON: "{}"))
        }
        let result = try #require(all["result"] as? [String: Any])
        let chats = try #require(result["chats"] as? [[String: Any]])
        #expect(chats.map { $0["title"] as? String } == ["release plan", "Groceries", "Release notes"])
        #expect(chats[0]["id"] as? String == newer.id.uuidString.lowercased())
        #expect(chats[0]["is_open"] as? Bool == true)
        #expect(chats[0]["is_harness_agent"] as? Bool == true)
        #expect((chats[0]["last_active"] as? String)?.hasSuffix("Z") == true)
        #expect(!chats.contains { $0["id"] as? String == me.id.uuidString.lowercased() })

        let filtered = try await asNativeChat(me.id) {
            try object(try await tool.execute(argumentsJSON: #"{"query":"RELEASE","limit":1}"#))
        }
        let filteredResult = try #require(filtered["result"] as? [String: Any])
        let titles = (filteredResult["chats"] as? [[String: Any]])?.compactMap { $0["title"] as? String }
        #expect(titles == ["release plan"])
        #expect(filteredResult["total_matching"] as? Int == 2)
        #expect(filteredResult["truncated"] as? Bool == true)
    }

    // MARK: - chat_send

    @Test func ambiguousTitleSendsNothingAndListsEveryMatch() async throws {
        let first = chat("Build", daysAgo: 3)
        let second = chat("build", daysAgo: 1)
        let backend = FakeRelayBackend([first, second, chat("Other")])
        let tool = ChatSendTool(backend: backend)

        let result = try await asNativeChat(UUID()) {
            try await tool.execute(argumentsJSON: #"{"to":"BUILD","message":"hello"}"#)
        }
        #expect(ToolEnvelope.isError(result))
        let message = ToolEnvelope.failureMessage(result)
        #expect(message.contains(first.id.uuidString.lowercased()))
        #expect(message.contains(second.id.uuidString.lowercased()))
        #expect(message.contains("Retry with the id"))
        #expect(message.contains("Nothing was sent"))
        #expect(backend.sent.isEmpty)
    }

    @Test func unknownTargetAndSelfAreRefused() async throws {
        let me = chat("Mine")
        let backend = FakeRelayBackend([me, chat("Docs")])
        let tool = ChatSendTool(backend: backend)

        try await asNativeChat(me.id) {
            let unknown = try await tool.execute(argumentsJSON: #"{"to":"Nope","message":"hi"}"#)
            #expect(ToolEnvelope.isError(unknown))
            #expect(ToolEnvelope.failureMessage(unknown).contains("No chat matches"))

            let byTitle = try await tool.execute(argumentsJSON: #"{"to":"Mine","message":"hi"}"#)
            #expect(ToolEnvelope.failureMessage(byTitle).contains("itself"))
            let byId = try await tool.execute(
                argumentsJSON: #"{"to":"\#(me.id.uuidString)","message":"hi"}"#
            )
            #expect(ToolEnvelope.failureMessage(byId).contains("itself"))
        }
        #expect(backend.sent.isEmpty)
    }

    @Test func deliversByTitleAndByIdWithTheReplyNote() async throws {
        let docs = chat("Docs")
        let me = UUID()
        let backend = FakeRelayBackend([docs])
        let tool = ChatSendTool(backend: backend)
        let replyTo = UUID()

        let first = try await asNativeChat(me) {
            try object(try await tool.execute(argumentsJSON: #"{"to":"  docs ","message":"ping"}"#))
        }
        let result = try #require(first["result"] as? [String: Any])
        #expect(result["to_chat_id"] as? String == docs.id.uuidString.lowercased())
        #expect(result["to_title"] as? String == "Docs")
        #expect((result["message_id"] as? String).flatMap(UUID.init(uuidString:)) != nil)
        #expect((result["note"] as? String)?.contains("reply will arrive") == true)

        _ = try await asNativeChat(me) {
            try await tool.execute(
                argumentsJSON:
                    #"{"to":"\#(docs.id.uuidString)","message":"re","in_reply_to":"\#(replyTo.uuidString)"}"#
            )
        }
        #expect(backend.sent.count == 2)
        #expect(backend.sent[0].inReplyTo == nil)
        #expect(backend.sent[1].inReplyTo == replyTo)
        #expect(backend.sent[1].to == docs.id)
    }

    @Test func sendFailuresFromTheServiceAreReported() async throws {
        final class Failing: ChatRelayToolBackend {
            let target: ChatRelayChatInfo
            init(_ target: ChatRelayChatInfo) { self.target = target }
            func chats() -> [ChatRelayChatInfo] { [target] }
            func title(of chatId: UUID) -> String? { "Me" }
            func send(
                fromChatId: UUID,
                fromTitle: String,
                toChatId: UUID,
                body: String,
                inReplyTo: UUID?
            ) throws -> ChatRelayMessage {
                throw ChatRelaySendError.loopGuard(limit: 3)
            }
            func hold(messageId: UUID, chatId: UUID, note: String?) throws -> ChatRelayMessage {
                throw ChatRelayHoldError.notPending(messageId)
            }
        }
        let target = chat("Docs")
        let tool = ChatSendTool(backend: Failing(target))
        let result = try await asNativeChat(UUID()) {
            try await tool.execute(argumentsJSON: #"{"to":"Docs","message":"hi"}"#)
        }
        #expect(ToolEnvelope.isError(result))
        #expect(ToolEnvelope.failureMessage(result).contains("3 messages"))
    }

    // MARK: - chat_hold

    @Test func holdValidatesItsArguments() async throws {
        let backend = FakeRelayBackend([])
        let id = UUID()
        backend.pending[id] = UUID()
        let tool = ChatHoldTool(backend: backend)
        let longNote = String(repeating: "n", count: 501)
        try await asNativeChat(UUID()) {
            for json in [
                "{}",
                #"{"message_id":""}"#,
                #"{"message_id":"not-a-uuid"}"#,
                #"{"message_id":42}"#,
                #"{"message_id":"\#(id.uuidString)","note":7}"#,
                #"{"message_id":"\#(id.uuidString)","note":"\#(longNote)"}"#,
                "not json",
            ] {
                let result = try await tool.execute(argumentsJSON: json)
                #expect(ToolEnvelope.isError(result), "expected a failure for \(json)")
            }
        }
        #expect(backend.held.isEmpty)
    }

    @Test func holdParametersDeclareRequiredAndRejectExtraProperties() throws {
        let hold = try #require(ChatHoldTool().parameters)
        let schema = try #require(hold.anyValue as? [String: Any])
        #expect(schema["additionalProperties"] as? Bool == false)
        #expect((schema["required"] as? [String]).map(Set.init) == ["message_id"])
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(Set(properties.keys) == ["message_id", "note"])
    }

    @Test func holdUsesTheCallingChatAndReportsTheDeadline() async throws {
        let me = UUID()
        let sender = UUID()
        let id = UUID()
        let backend = FakeRelayBackend([])
        backend.pending[id] = sender
        let tool = ChatHoldTool(backend: backend)

        let json = try await asNativeChat(me) {
            try object(
                try await tool.execute(
                    argumentsJSON: #"{"message_id":" \#(id.uuidString) ","note":"  after the build  "}"#
                )
            )
        }
        #expect(backend.held == [.init(messageId: id, chatId: me, note: "after the build")])
        let result = try #require(json["result"] as? [String: Any])
        #expect(result["message_id"] as? String == id.uuidString.lowercased())
        #expect(result["from_chat_id"] as? String == sender.uuidString.lowercased())
        #expect((result["deadline"] as? String)?.hasSuffix("Z") == true)
        #expect((result["note"] as? String)?.contains("in_reply_to") == true)

        // A harness call holds as the token's chat.
        let harnessChat = UUID()
        _ = try await asHarnessChat(harnessChat) {
            try await tool.execute(argumentsJSON: #"{"message_id":"\#(id.uuidString)"}"#)
        }
        #expect(backend.held.last?.chatId == harnessChat)
    }

    @Test func holdOfAMessageNotPendingIsRefused() async throws {
        let backend = FakeRelayBackend([])
        let tool = ChatHoldTool(backend: backend)
        let id = UUID()
        let result = try await asNativeChat(UUID()) {
            try await tool.execute(argumentsJSON: #"{"message_id":"\#(id.uuidString)"}"#)
        }
        #expect(ToolEnvelope.isError(result))
        #expect(ToolEnvelope.failureMessage(result).contains("not waiting for a reply from this chat"))
    }

    @Test func holdRefusesWithoutChatContext() async throws {
        let backend = FakeRelayBackend([])
        let id = UUID()
        backend.pending[id] = UUID()
        let tool = ChatHoldTool(backend: backend)
        let bare = try await tool.execute(argumentsJSON: #"{"message_id":"\#(id.uuidString)"}"#)
        #expect(ToolEnvelope.isError(bare))
        #expect(ToolEnvelope.failureMessage(bare).contains("no chat context"))
        let external = try await ChatExecutionContext.$isExternalSurface.withValue(true) {
            try await ChatExecutionContext.$currentSessionId.withValue(UUID().uuidString) {
                try await tool.execute(argumentsJSON: #"{"message_id":"\#(id.uuidString)"}"#)
            }
        }
        #expect(ToolEnvelope.isError(external))
        #expect(backend.held.isEmpty)
    }

    // MARK: - Sender identity

    @Test func senderComesFromTheNativeChatContextNotFromArguments() async throws {
        let me = UUID()
        let impostor = UUID()
        let docs = chat("Docs")
        let backend = FakeRelayBackend([docs])
        backend.senderTitle = "My real title"
        let tool = ChatSendTool(backend: backend)

        _ = try await asNativeChat(me) {
            try await tool.execute(
                argumentsJSON:
                    #"{"to":"Docs","message":"hi","from":"\#(impostor.uuidString)","from_chat_id":"\#(impostor.uuidString)","from_title":"Forged"}"#
            )
        }
        #expect(backend.sent.count == 1)
        #expect(backend.sent[0].from == me)
        #expect(backend.sent[0].fromTitle == "My real title")
    }

    @Test func harnessCallsUseTheTokensChat() async throws {
        let harnessChat = UUID()
        let backend = FakeRelayBackend([chat("Docs")])
        let tool = ChatSendTool(backend: backend)

        // Even with an unrelated session id bound, the harness chat wins.
        let result = try await ChatExecutionContext.$currentSessionId.withValue(UUID().uuidString) {
            try await asHarnessChat(harnessChat) {
                try await tool.execute(argumentsJSON: #"{"to":"Docs","message":"hi"}"#)
            }
        }
        #expect(!ToolEnvelope.isError(result))
        #expect(backend.sent.first?.from == harnessChat)
    }

    @Test func refusesWithoutChatContext() async throws {
        let backend = FakeRelayBackend([chat("Docs")])
        let send = ChatSendTool(backend: backend)
        let list = ChatListTool(backend: backend)

        // No session at all.
        let bare = try await send.execute(argumentsJSON: #"{"to":"Docs","message":"hi"}"#)
        #expect(ToolEnvelope.isError(bare))
        #expect(ToolEnvelope.failureMessage(bare).contains("no chat context"))
        let listed = try await list.execute(argumentsJSON: "{}")
        #expect(ToolEnvelope.isError(listed))

        // An external surface that happens to carry a session id (an HTTP
        // run) is not a chat either.
        let external = try await ChatExecutionContext.$isExternalSurface.withValue(true) {
            try await ChatExecutionContext.$currentSessionId.withValue(UUID().uuidString) {
                try await send.execute(argumentsJSON: #"{"to":"Docs","message":"hi"}"#)
            }
        }
        #expect(ToolEnvelope.isError(external))
        #expect(backend.sent.isEmpty)
    }

    // MARK: - External surfaces

    @Test func bothToolsAreOnTheExternalDenyList() {
        #expect(ToolRegistry.externallyDeniedToolNames.contains("chat_list"))
        #expect(ToolRegistry.externallyDeniedToolNames.contains("chat_send"))
        #expect(ToolRegistry.externallyDeniedToolNames.contains("chat_hold"))
        #expect(ExternalMCPToolPolicy.externalMCPDenialMessage(for: "chat_hold") != nil)
        #expect(ExternalMCPToolPolicy.externalMCPDenialMessage(for: "chat_send") != nil)
        #expect(!ExternalMCPToolPolicy.isToolVisibleToExternalMCP(name: "chat_list", enabled: true))
    }

    @Test func externalSurfacesStayDeniedUnlessItIsAVerifiedHarnessChat() async throws {
        try await ChatExecutionContext.$isExternalSurface.withValue(true) {
            #expect(ToolRegistry.isDeniedForCurrentSurface("chat_send"))
            #expect(ToolRegistry.isDeniedForCurrentSurface("chat_list"))
            #expect(ToolRegistry.isDeniedForCurrentSurface("chat_hold"))
            try await ChatExecutionContext.$harnessChatId.withValue(UUID()) {
                #expect(!ToolRegistry.isDeniedForCurrentSurface("chat_send"))
                #expect(!ToolRegistry.isDeniedForCurrentSurface("chat_hold"))
                // The carve-out is only for the two chat tools.
                #expect(ToolRegistry.isDeniedForCurrentSurface("file_write"))
            }
        }
    }

    @Test func bothToolsAreRegisteredBuiltIns() {
        let names = Set(ToolRegistry.makeBuiltInToolSet().builtIns.map(\.name))
        #expect(names.isSuperset(of: ["chat_list", "chat_send", "chat_hold"]))
    }

    // MARK: - The global setting

    private func withSetting<T>(
        _ enabled: Bool,
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let store = ChatRelayConfigurationStore.shared
        let previousDirectory = store.overrideDirectory
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-relay-config-\(UUID().uuidString)")
        store.overrideDirectory = directory
        store.setAllAgentsEnabled(enabled)
        defer {
            store.overrideDirectory = previousDirectory
            try? FileManager.default.removeItem(at: directory)
        }
        return try await body()
    }

    @Test func settingDefaultsOffAndPersists() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-relay-config-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatRelayConfigurationStore(overrideDirectory: directory)
        #expect(store.allAgentsEnabled == false)
        store.setAllAgentsEnabled(true)
        let reloaded = ChatRelayConfigurationStore(overrideDirectory: directory)
        #expect(reloaded.allAgentsEnabled == true)
    }

    @Test func permissionFollowsTheSetting() async {
        await withSetting(false) {
            #expect(ChatSendTool().defaultPermissionPolicy == .ask)
            #expect(ChatListTool().defaultPermissionPolicy == .ask)
            #expect(ChatHoldTool().defaultPermissionPolicy == .ask)
        }
        await withSetting(true) {
            #expect(ChatSendTool().defaultPermissionPolicy == .auto)
            #expect(ChatListTool().defaultPermissionPolicy == .auto)
            #expect(ChatHoldTool().defaultPermissionPolicy == .auto)
        }
    }

    @Test func settingOffKeepsToolsOutOfAnAgentsBaselineAndHarnessSurface() async {
        await SandboxTestLock.runWithStoragePaths {
            await withSetting(false) {
                let manager = AgentManager.shared
                let agent = Agent(
                    name: "ChatRelayOff-\(UUID().uuidString.prefix(6))",
                    agentAddress: "test-chat-relay-\(UUID().uuidString)"
                )
                manager.add(agent)
                let resolved = Set(
                    SystemPromptComposer.resolveTools(agentId: agent.id, executionMode: .none)
                        .map(\.function.name)
                )
                #expect(resolved.isDisjoint(with: ["chat_list", "chat_send", "chat_hold"]))
                let surface = HarnessToolSurface.names(agentId: agent.id, allowsConfigWrites: false)
                #expect(surface.isDisjoint(with: ["chat_list", "chat_send", "chat_hold"]))
                _ = await manager.delete(id: agent.id)
            }
        }
    }

    @Test func settingOnGivesHarnessAndNativeAgentsBothTools() async {
        await SandboxTestLock.runWithStoragePaths {
            await withSetting(true) {
                let manager = AgentManager.shared
                let agent = Agent(
                    name: "ChatRelayOn-\(UUID().uuidString.prefix(6))",
                    agentAddress: "test-chat-relay-\(UUID().uuidString)"
                )
                manager.add(agent)
                let resolved = Set(
                    SystemPromptComposer.resolveTools(agentId: agent.id, executionMode: .none)
                        .map(\.function.name)
                )
                #expect(resolved.isSuperset(of: ["chat_list", "chat_send", "chat_hold"]))

                let surface = HarnessToolSurface.names(agentId: agent.id, allowsConfigWrites: false)
                #expect(surface.isSuperset(of: ["chat_list", "chat_send", "chat_hold"]))

                // The default agent (the Orchestrator) gets them too.
                let defaultSurface = HarnessToolSurface.names(
                    agentId: Agent.defaultId,
                    allowsConfigWrites: false
                )
                #expect(defaultSurface.isSuperset(of: ["chat_list", "chat_send", "chat_hold"]))

                // The bridge's per-token policy accepts them without a pick.
                let grant = HarnessGrant(
                    agentId: agent.id,
                    chatId: UUID(),
                    allowsConfigWrites: false,
                    allowedToolNames: nil,
                    expiresAt: nil
                )
                #expect(HarnessGrantStore.agentPolicyAllows(grant, toolName: "chat_send"))
                #expect(HarnessGrantStore.agentPolicyAllows(grant, toolName: "chat_hold"))
                _ = await manager.delete(id: agent.id)
            }
        }
    }

    @Test func harnessFilterStillStripsOtherDeniedTools() {
        let filtered = HarnessToolSurface.filtered(["chat_send", "chat_hold", "file_write", "osaurus_inspect"])
        #expect(filtered == ["osaurus_inspect"])
    }
}

@MainActor
@Suite("Chat relay addressable sessions")
struct ChatRelayAddressableSessionsTests {
    private func ids(_ sessions: [ChatSessionData]) -> Set<UUID> {
        Set(LiveChatRelayToolBackend.addressableSessions(sessions).map(\.id))
    }

    @Test func chatSourceIsIncluded() {
        let s = ChatSessionData(source: .chat)
        #expect(ids([s]) == [s.id])
    }

    @Test func everyNonChatSourceIsIncluded() {
        let all = [
            ChatSessionData(source: .imported),
            ChatSessionData(source: .delegation),
            ChatSessionData(source: .automation),
            ChatSessionData(source: .schedule),
        ]
        #expect(ids(all) == Set(all.map(\.id)))
    }

    @Test func pinnedImportedChatIsIncluded() {
        let s = ChatSessionData(source: .imported, pinned: true)
        #expect(ids([s]) == [s.id])
    }

    @Test func archivedChatsAreExcludedForAnySource() {
        let all = [
            ChatSessionData(source: .chat, archived: true),
            ChatSessionData(source: .imported, archived: true),
            ChatSessionData(source: .delegation, archived: true),
        ]
        #expect(ids(all).isEmpty)
    }

    @Test func workspaceTeammateAgentChatIsExcluded() {
        let teammate = ChatSessionData(
            source: .chat,
            workspace: WorkspaceSessionContext(workspaceId: "ws", agentAddress: "0xabc")
        )
        #expect(teammate.isWorkspaceAgentChat)
        let plain = ChatSessionData(source: .chat)
        #expect(ids([teammate, plain]) == [plain.id])
    }
}
