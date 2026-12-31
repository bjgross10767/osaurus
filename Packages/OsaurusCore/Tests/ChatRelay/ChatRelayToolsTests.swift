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
        var replyNeeded = true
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
    /// When set, an `in_reply_to` outside it is sent as a new message about
    /// that one, as the relay does for a chat that may not answer it.
    var answerable: Set<UUID>?
    /// When set, sends are reported as queued with this place and reason.
    var queueAs: (position: Int, reason: ChatRelayQueueReason)?

    init(_ stored: [ChatRelayChatInfo]) { self.stored = stored }

    func chats() -> [ChatRelayChatInfo] { stored }
    func title(of chatId: UUID) -> String? { senderTitle }

    func send(
        fromChatId: UUID,
        fromTitle: String,
        toChatId: UUID,
        body: String,
        inReplyTo: UUID?,
        replyNeeded: Bool
    ) throws -> ChatRelaySendReceipt {
        sent.append(
            Sent(
                from: fromChatId,
                fromTitle: fromTitle,
                to: toChatId,
                body: body,
                inReplyTo: inReplyTo,
                replyNeeded: replyNeeded
            )
        )
        let isReply = inReplyTo.map { answerable?.contains($0) ?? true } ?? false
        let message = ChatRelayMessage(
            fromChatId: fromChatId,
            fromTitle: fromTitle,
            toChatId: toChatId,
            body: body,
            inReplyTo: isReply ? inReplyTo : nil,
            regarding: isReply ? nil : inReplyTo,
            replyNeeded: replyNeeded
        )
        let delivery: ChatRelayDelivery =
            queueAs.map { .queued(position: $0.position, reason: $0.reason) } ?? .delivered
        return ChatRelaySendReceipt(message: message, delivery: delivery)
    }

    var archiveCalls: [(UUID, Bool)] = []

    struct Created: Equatable {
        let id: UUID
        let createdBy: UUID
        let agentId: UUID
        let title: String?
        let projectId: UUID?
        let open: Bool
    }

    var projectList: [ChatRelayProjectInfo] = []
    var projectCalls: [(chat: UUID, project: UUID?)] = []
    var projectsCreated: [String] = []

    var agentList: [ChatRelayAgentInfo] = []
    var chatAgents: [UUID: UUID] = [:]
    var created: [Created] = []
    /// Refused by the up-front check and by `createChat`, as the relay does.
    var createError: ChatRelayCreateError?
    /// Refused by `createChat` only, after the check passed.
    var createFailure: (any Error)?
    var projectsDiscarded: [UUID] = []

    func agents() -> [ChatRelayAgentInfo] { agentList }
    func agentId(ofChat chatId: UUID) -> UUID? { chatAgents[chatId] }
    /// Agents above every caller's trust level.
    var higherAgents: Set<UUID> = []
    func mayStart(agentId: UUID, by caller: UUID) -> Bool { !higherAgents.contains(agentId) }
    func checkCanCreateChat(createdBy: UUID) throws {
        if let createError { throw createError }
    }
    func createChat(createdBy: UUID, agentId: UUID, title: String?, projectId: UUID?, open: Bool) throws -> UUID {
        if let createError { throw createError }
        if let createFailure { throw createFailure }
        let id = UUID()
        created.append(
            Created(id: id, createdBy: createdBy, agentId: agentId, title: title, projectId: projectId, open: open)
        )
        return id
    }

    func projects() -> [ChatRelayProjectInfo] { projectList }
    func createProject(name: String) -> ChatRelayProjectInfo {
        let project = ChatRelayProjectInfo(id: UUID(), name: name)
        projectList.append(project)
        projectsCreated.append(name)
        return project
    }
    func discardNewProject(id: UUID) {
        projectsDiscarded.append(id)
        projectList.removeAll { $0.id == id }
    }
    func setProject(chatId: UUID, projectId: UUID?) {
        projectCalls.append((chatId, projectId))
        stored = stored.map { info in
            var info = info
            if info.id == chatId {
                info.projectId = projectId
                info.projectName = projectList.first { $0.id == projectId }?.name
            }
            return info
        }
    }

    func setArchived(chatId: UUID, archived: Bool) {
        archiveCalls.append((chatId, archived))
        stored = stored.map { info in
            var info = info
            if info.id == chatId { info.isArchived = archived }
            return info
        }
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
    harness: Bool = false,
    archived: Bool = false
) -> ChatRelayChatInfo {
    ChatRelayChatInfo(
        id: UUID(),
        title: title,
        lastActive: Date(timeIntervalSince1970: 1_800_000_000 - daysAgo * 86_400),
        isOpen: open,
        isHarnessAgent: harness,
        isArchived: archived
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
                #"{"to":"Docs","message":"hi","reply_needed":"no"}"#,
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

    @Test func aSendTheRelayDoesNotTakeAsAReplySaysSo() async throws {
        let docs = chat("Docs")
        let backend = FakeRelayBackend([docs])
        let owed = UUID()
        let notOwed = UUID()
        backend.answerable = [owed]
        let tool = ChatSendTool(backend: backend)

        let reply = try await asNativeChat(UUID()) {
            try object(
                try await tool.execute(
                    argumentsJSON: #"{"to":"Docs","message":"re","in_reply_to":"\#(owed.uuidString)"}"#
                )
            )
        }
        let replyResult = try #require(reply["result"] as? [String: Any])
        #expect(replyResult["is_reply"] as? Bool == true)
        #expect(replyResult["regarding"] == nil)
        #expect((replyResult["note"] as? String)?.contains("Delivered as a reply") == true)

        let about = try await asNativeChat(UUID()) {
            try object(
                try await tool.execute(
                    argumentsJSON: #"{"to":"Docs","message":"re","in_reply_to":"\#(notOwed.uuidString)"}"#
                )
            )
        }
        let aboutResult = try #require(about["result"] as? [String: Any])
        #expect(aboutResult["is_reply"] as? Bool == false)
        #expect(aboutResult["regarding"] as? String == notOwed.uuidString.lowercased())
        let note = try #require(aboutResult["note"] as? String)
        #expect(note.contains("new message about \(notOwed.uuidString.lowercased()), not as a reply"))
        #expect(note.contains("reply will arrive"))
    }

    @Test func sendWithNoReplyNeededPassesItOnAndSaysSo() async throws {
        let docs = chat("Docs")
        let backend = FakeRelayBackend([docs])
        let tool = ChatSendTool(backend: backend)

        let response = try await asNativeChat(UUID()) {
            try object(
                try await tool.execute(argumentsJSON: #"{"to":"Docs","message":"done","reply_needed":false}"#)
            )
        }
        let result = try #require(response["result"] as? [String: Any])
        #expect(result["reply_needed"] as? Bool == false)
        #expect(result["is_reply"] as? Bool == false)
        #expect((result["note"] as? String)?.contains("No reply was asked for") == true)
        _ = try await asNativeChat(UUID()) {
            try await tool.execute(argumentsJSON: #"{"to":"Docs","message":"q","reply_needed":null}"#)
        }
        #expect(backend.sent.map(\.replyNeeded) == [false, true])

        let schema = try #require(ChatSendTool().parameters?.anyValue as? [String: Any])
        let properties = try #require(schema["properties"] as? [String: Any])
        let replyNeeded = try #require(properties["reply_needed"] as? [String: Any])
        #expect(replyNeeded["type"] as? String == "boolean")
    }

    @Test func aQueuedSendSaysQueuedWithItsPlaceAndReasonAndNeverNothingWasSent() async throws {
        let docs = chat("Docs")
        let backend = FakeRelayBackend([docs])
        backend.queueAs = (position: 2, reason: .paced)
        let tool = ChatSendTool(backend: backend)

        let response = try await asNativeChat(UUID()) {
            try object(try await tool.execute(argumentsJSON: #"{"to":"Docs","message":"next step"}"#))
        }
        #expect(response["ok"] as? Bool != false)
        let result = try #require(response["result"] as? [String: Any])
        #expect(result["status"] as? String == "queued")
        #expect(result["queue_position"] as? Int == 2)
        #expect(result["queue_reason"] as? String == "paced")
        let note = try #require(result["note"] as? String)
        #expect(note.contains("Queued, not lost"))
        #expect(note.contains("number 2 in line"))
        #expect(note.contains("Do not send it again"))
        #expect(!note.contains("Nothing was sent"))
        #expect(!note.contains("Delivered"))
        for reason in [ChatRelayQueueReason.busy, .paced, .starting] {
            let text = ChatRelayToolResults.queuedNote(position: 1, reason: reason)
            #expect(text.contains("arrives by itself"))
            #expect(!text.contains("person") && !text.contains("owner") && !text.contains("Deliver Waiting"))
        }

        backend.queueAs = (position: 1, reason: .busy)
        let woken = try await asNativeChat(UUID()) {
            try object(try await tool.execute(argumentsJSON: #"{"to":"Docs","message":"again"}"#))
        }
        let wokenResult = try #require(woken["result"] as? [String: Any])
        #expect(wokenResult["queue_reason"] as? String == "busy")
        #expect((wokenResult["note"] as? String)?.contains("next in line") == true)

        backend.queueAs = nil
        let delivered = try await asNativeChat(UUID()) {
            try object(try await tool.execute(argumentsJSON: #"{"to":"Docs","message":"done"}"#))
        }
        let deliveredResult = try #require(delivered["result"] as? [String: Any])
        #expect(deliveredResult["status"] as? String == "delivered")
        #expect(deliveredResult["queue_position"] == nil)
        #expect(ChatSendTool().description.contains("queued"))
    }

    @Test func chatListShowsWaitingMessages() async throws {
        var busy = chat("Busy")
        busy.waitingMessages = 3
        let idle = chat("Idle")
        let tool = ChatListTool(backend: FakeRelayBackend([busy, idle]))
        let response = try await asNativeChat(UUID()) {
            try object(try await tool.execute(argumentsJSON: "{}"))
        }
        let result = try #require(response["result"] as? [String: Any])
        let rows = try #require(result["chats"] as? [[String: Any]])
        let byTitle = Dictionary(uniqueKeysWithValues: rows.map { ($0["title"] as? String ?? "", $0) })
        #expect(byTitle["Busy"]?["waiting_messages"] as? Int == 3)
        #expect(byTitle["Idle"]?["waiting_messages"] == nil)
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
                inReplyTo: UUID?,
                replyNeeded: Bool
            ) throws -> ChatRelaySendReceipt {
                throw ChatRelaySendError.invalidBody(.bodyTooLong(count: 9000, limit: 8000))
            }
            func hold(messageId: UUID, chatId: UUID, note: String?) throws -> ChatRelayMessage {
                throw ChatRelayHoldError.notPending(messageId)
            }
            func setArchived(chatId: UUID, archived: Bool) {}
            func agents() -> [ChatRelayAgentInfo] { [] }
            func mayStart(agentId: UUID, by caller: UUID) -> Bool { true }
            func agentId(ofChat chatId: UUID) -> UUID? { nil }
            func checkCanCreateChat(createdBy: UUID) throws {}
            func createChat(
                createdBy: UUID,
                agentId: UUID,
                title: String?,
                projectId: UUID?,
                open: Bool
            ) throws -> UUID { UUID() }
            func projects() -> [ChatRelayProjectInfo] { [] }
            func createProject(name: String) -> ChatRelayProjectInfo { ChatRelayProjectInfo(id: UUID(), name: name) }
            func discardNewProject(id: UUID) {}
            func setProject(chatId: UUID, projectId: UUID?) {}
        }
        let target = chat("Docs")
        let tool = ChatSendTool(backend: Failing(target))
        let result = try await asNativeChat(UUID()) {
            try await tool.execute(argumentsJSON: #"{"to":"Docs","message":"hi"}"#)
        }
        #expect(ToolEnvelope.isError(result))
        #expect(ToolEnvelope.failureMessage(result).contains("the limit is 8000"))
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

    // MARK: - chat_archive / chat_unarchive

    private func result(_ json: String) throws -> [String: Any] {
        try #require(try object(json)["result"] as? [String: Any])
    }

    @Test func archiveByTitleAndById() async throws {
        let docs = chat("Docs")
        let notes = chat("Notes")
        let backend = FakeRelayBackend([docs, notes])
        let tool = ChatArchiveTool(backend: backend)

        let byTitle = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"to":" docs "}"#))
        }
        #expect(byTitle["ok"] as? Bool == true)
        #expect(byTitle["chat_id"] as? String == docs.id.uuidString.lowercased())
        #expect(byTitle["title"] as? String == "Docs")
        #expect(byTitle["archived"] as? Bool == true)
        #expect(byTitle["changed"] as? Bool == true)

        let byId = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"to":"\#(notes.id.uuidString)"}"#))
        }
        #expect(byId["chat_id"] as? String == notes.id.uuidString.lowercased())
        #expect(backend.archiveCalls.map(\.0) == [docs.id, notes.id])
        #expect(backend.archiveCalls.allSatisfy { $0.1 })
    }

    @Test func aChatMayArchiveItself() async throws {
        let me = chat("Finished work")
        let backend = FakeRelayBackend([me, chat("Other")])
        let tool = ChatArchiveTool(backend: backend)
        let byId = try await asNativeChat(me.id) {
            try result(try await tool.execute(argumentsJSON: #"{"to":"\#(me.id.uuidString)"}"#))
        }
        #expect(byId["changed"] as? Bool == true)
        #expect(backend.archiveCalls.first?.0 == me.id)

        // By title too, from a harness chat.
        let other = chat("Harness work")
        let harnessBackend = FakeRelayBackend([other])
        let harnessTool = ChatArchiveTool(backend: harnessBackend)
        _ = try await asHarnessChat(other.id) {
            try await harnessTool.execute(argumentsJSON: #"{"to":"Harness work"}"#)
        }
        #expect(harnessBackend.archiveCalls.first?.0 == other.id)
    }

    @Test func archivingAnArchivedChatReportsNoChange() async throws {
        let old = chat("Old", archived: true)
        let backend = FakeRelayBackend([old])
        let archive = ChatArchiveTool(backend: backend)
        let json = try await asNativeChat(UUID()) {
            try result(try await archive.execute(argumentsJSON: #"{"to":"Old"}"#))
        }
        #expect(json["ok"] as? Bool == true)
        #expect(json["archived"] as? Bool == true)
        #expect(json["changed"] as? Bool == false)
        #expect(backend.archiveCalls.isEmpty)

        let active = chat("Live")
        let activeBackend = FakeRelayBackend([active])
        let unarchive = ChatUnarchiveTool(backend: activeBackend)
        let back = try await asNativeChat(UUID()) {
            try result(try await unarchive.execute(argumentsJSON: #"{"to":"\#(active.id.uuidString)"}"#))
        }
        #expect(back["archived"] as? Bool == false)
        #expect(back["changed"] as? Bool == false)
        #expect(activeBackend.archiveCalls.isEmpty)
    }

    @Test func ambiguousArchiveChangesNothingAndListsMatches() async throws {
        let first = chat("Build", daysAgo: 3)
        let second = chat("build", daysAgo: 1)
        let backend = FakeRelayBackend([first, second])
        let tool = ChatArchiveTool(backend: backend)
        let out = try await asNativeChat(UUID()) {
            try await tool.execute(argumentsJSON: #"{"to":"BUILD"}"#)
        }
        #expect(ToolEnvelope.isError(out))
        let message = ToolEnvelope.failureMessage(out)
        #expect(message.contains(first.id.uuidString.lowercased()))
        #expect(message.contains(second.id.uuidString.lowercased()))
        #expect(message.contains("Nothing was changed"))
        #expect(backend.archiveCalls.isEmpty)
    }

    @Test func unarchiveResolvesOnlyArchivedChats() async throws {
        let live = chat("Report", daysAgo: 0)
        let archived = chat("Report", daysAgo: 4, archived: true)
        let backend = FakeRelayBackend([live, archived])
        let tool = ChatUnarchiveTool(backend: backend)
        // Two chats share the title, but only one is archived: no ambiguity.
        let json = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"to":"report"}"#))
        }
        #expect(json["chat_id"] as? String == archived.id.uuidString.lowercased())
        #expect(json["archived"] as? Bool == false)
        #expect(json["changed"] as? Bool == true)
        #expect(backend.archiveCalls.count == 1)
        #expect(backend.archiveCalls[0].0 == archived.id)
        #expect(backend.archiveCalls[0].1 == false)

        let unknown = try await asNativeChat(UUID()) {
            try await tool.execute(argumentsJSON: #"{"to":"Nothing like it"}"#)
        }
        #expect(ToolEnvelope.failureMessage(unknown).contains("No chat matches"))
    }

    @Test func archiveToolsValidateArgumentsAndNeedAChat() async throws {
        let backend = FakeRelayBackend([chat("Docs")])
        for tool in [ChatArchiveTool(backend: backend), ChatUnarchiveTool(backend: backend)] as [any OsaurusTool] {
            try await asNativeChat(UUID()) {
                for json in ["{}", #"{"to":"  "}"#, #"{"to":3}"#, "not json"] {
                    let out = try await tool.execute(argumentsJSON: json)
                    #expect(ToolEnvelope.isError(out), "expected a failure for \(json)")
                }
            }
            let bare = try await tool.execute(argumentsJSON: #"{"to":"Docs"}"#)
            #expect(ToolEnvelope.failureMessage(bare).contains("no chat context"))
            let external = try await ChatExecutionContext.$isExternalSurface.withValue(true) {
                try await ChatExecutionContext.$currentSessionId.withValue(UUID().uuidString) {
                    try await tool.execute(argumentsJSON: #"{"to":"Docs"}"#)
                }
            }
            #expect(ToolEnvelope.isError(external))
        }
        #expect(backend.archiveCalls.isEmpty)
    }

    @Test func listFiltersByArchivedState() async throws {
        let active = chat("Active", daysAgo: 1)
        let archived = chat("Shelved", daysAgo: 2, archived: true)
        let backend = FakeRelayBackend([active, archived])
        let tool = ChatListTool(backend: backend)
        func titles(_ args: String) async throws -> [String] {
            let json = try await asNativeChat(UUID()) {
                try result(try await tool.execute(argumentsJSON: args))
            }
            let rows = try #require(json["chats"] as? [[String: Any]])
            return rows.compactMap { $0["title"] as? String }
        }
        #expect(try await titles("{}") == ["Active"])
        #expect(try await titles(#"{"archived":"exclude"}"#) == ["Active"])
        #expect(try await titles(#"{"archived":"only"}"#) == ["Shelved"])
        #expect(try await titles(#"{"archived":"include"}"#) == ["Active", "Shelved"])

        let rows = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"archived":"include"}"#))
        }
        let flags = (rows["chats"] as? [[String: Any]])?.map { $0["archived"] as? Bool }
        #expect(flags == [false, true])

        let bad = try await asNativeChat(UUID()) {
            try await tool.execute(argumentsJSON: #"{"archived":"all"}"#)
        }
        #expect(ToolEnvelope.isError(bad))
    }

    @Test func sendToAnArchivedChatSaysToUnarchiveIt() async throws {
        let archived = chat("Shelved", archived: true)
        let backend = FakeRelayBackend([archived, chat("Docs")])
        let tool = ChatSendTool(backend: backend)
        try await asNativeChat(UUID()) {
            for to in ["Shelved", archived.id.uuidString] {
                let out = try await tool.execute(argumentsJSON: #"{"to":"\#(to)","message":"hi"}"#)
                #expect(ToolEnvelope.isError(out))
                #expect(ToolEnvelope.failureMessage(out).contains("that chat is archived; unarchive it first"))
            }
            let unknown = try await tool.execute(argumentsJSON: #"{"to":"Nope","message":"hi"}"#)
            #expect(!ToolEnvelope.failureMessage(unknown).contains("archived"))
        }
        #expect(backend.sent.isEmpty)
    }

    // MARK: - chat_create

    private let writer = ChatRelayAgentInfo(id: UUID(), name: "Writer", isHarnessAgent: false)
    private let coder = ChatRelayAgentInfo(id: UUID(), name: "Coder", isHarnessAgent: true)
    private let orchestrator = ChatRelayAgentInfo(id: Agent.defaultId, name: "Osaurus", isHarnessAgent: false)

    private func createBackend() -> FakeRelayBackend {
        let backend = FakeRelayBackend([])
        backend.agentList = [orchestrator, writer, coder]
        return backend
    }

    @Test func createDefaultsToTheCallingChatsAgent() async throws {
        let me = UUID()
        let backend = createBackend()
        backend.chatAgents[me] = coder.id
        let tool = ChatCreateTool(backend: backend)
        let json = try await asNativeChat(me) { try result(try await tool.execute(argumentsJSON: "{}")) }
        #expect(backend.created.count == 1)
        let made = backend.created[0]
        #expect(made.createdBy == me && made.agentId == coder.id && made.title == nil && made.open == false)
        #expect(json["ok"] as? Bool == true)
        #expect(json["chat_id"] as? String == made.id.uuidString.lowercased())
        #expect(json["agent_id"] as? String == coder.id.uuidString.lowercased())
        #expect(json["agent_name"] as? String == "Coder")
        #expect(json["title"] as? String == "New Chat")
        #expect(json["opened"] as? Bool == false)
        #expect(json["message_id"] == nil)
        // Empty create: no message goes anywhere.
        #expect(backend.sent.isEmpty)

        // A caller whose agent is unknown gets the Default agent.
        let other = UUID()
        _ = try await asNativeChat(other) { try await tool.execute(argumentsJSON: "{}") }
        #expect(backend.created.last?.agentId == Agent.defaultId)
    }

    @Test func createWithANamedAgentByNameOrId() async throws {
        let backend = createBackend()
        let tool = ChatCreateTool(backend: backend)
        try await asNativeChat(UUID()) {
            _ = try await tool.execute(argumentsJSON: #"{"agent":"  writer ","title":"Draft the memo"}"#)
            _ = try await tool.execute(argumentsJSON: #"{"agent":"\#(coder.id.uuidString)"}"#)
        }
        #expect(backend.created.map(\.agentId) == [writer.id, coder.id])
        #expect(backend.created[0].title == "Draft the memo")
    }

    @Test func createRefusesAnAmbiguousOrUnknownAgent() async throws {
        let backend = createBackend()
        let twin = ChatRelayAgentInfo(id: UUID(), name: "WRITER", isHarnessAgent: false)
        backend.agentList.append(twin)
        let tool = ChatCreateTool(backend: backend)
        try await asNativeChat(UUID()) {
            let ambiguous = try await tool.execute(argumentsJSON: #"{"agent":"Writer"}"#)
            #expect(ToolEnvelope.isError(ambiguous))
            let message = ToolEnvelope.failureMessage(ambiguous)
            #expect(message.contains(writer.id.uuidString.lowercased()))
            #expect(message.contains(twin.id.uuidString.lowercased()))
            #expect(message.contains("No chat was created"))

            let unknown = try await tool.execute(argumentsJSON: #"{"agent":"Nobody"}"#)
            #expect(ToolEnvelope.failureMessage(unknown).contains("No agent matches"))
        }
        #expect(backend.created.isEmpty)
    }

    @Test func createWithAMessageDeliversItThroughTheRelay() async throws {
        let me = UUID()
        let backend = createBackend()
        backend.senderTitle = "Planner"
        let tool = ChatCreateTool(backend: backend)
        let json = try await asNativeChat(me) {
            try result(
                try await tool.execute(argumentsJSON: #"{"agent":"Writer","message":"Draft the release notes."}"#)
            )
        }
        let made = try #require(backend.created.first)
        #expect(
            backend.sent == [
                .init(from: me, fromTitle: "Planner", to: made.id, body: "Draft the release notes.", inReplyTo: nil)
            ]
        )
        #expect((json["message_id"] as? String).flatMap(UUID.init(uuidString:)) != nil)
        #expect((json["note"] as? String)?.contains("reply will arrive") == true)
    }

    @Test func createRefusesABadMessageBeforeCreatingAnything() async throws {
        let backend = createBackend()
        let tool = ChatCreateTool(backend: backend)
        let long = String(repeating: "x", count: 8001)
        try await asNativeChat(UUID()) {
            for json in [
                #"{"message":"   "}"#,
                #"{"message":"\#(long)"}"#,
                #"{"open":"yes"}"#,
                #"{"agent":5}"#,
                #"{"title":"\#(String(repeating: "t", count: 201))"}"#,
                "not json",
            ] {
                let out = try await tool.execute(argumentsJSON: json)
                #expect(ToolEnvelope.isError(out), "expected a failure for \(json.prefix(40))")
            }
        }
        #expect(backend.created.isEmpty)
    }

    @Test func createOpensAWindowOnlyWhenAsked() async throws {
        let backend = createBackend()
        let tool = ChatCreateTool(backend: backend)
        let opened = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"open":true}"#))
        }
        let background = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"open":false}"#))
        }
        #expect(backend.created.map(\.open) == [true, false])
        #expect(opened["opened"] as? Bool == true)
        #expect(background["opened"] as? Bool == false)
    }

    @Test func createReportsTheRateLimit() async throws {
        let backend = createBackend()
        backend.createError = .rateLimited(limit: 10)
        let tool = ChatCreateTool(backend: backend)
        let out = try await asNativeChat(UUID()) {
            try await tool.execute(argumentsJSON: #"{"message":"hi"}"#)
        }
        #expect(ToolEnvelope.isError(out))
        #expect(ToolEnvelope.failureMessage(out).contains("10 chats in the last hour"))
        #expect(backend.sent.isEmpty)
    }

    @Test func createNeedsAChat() async throws {
        let backend = createBackend()
        let tool = ChatCreateTool(backend: backend)
        let bare = try await tool.execute(argumentsJSON: "{}")
        #expect(ToolEnvelope.failureMessage(bare).contains("no chat context"))
        let external = try await ChatExecutionContext.$isExternalSurface.withValue(true) {
            try await ChatExecutionContext.$currentSessionId.withValue(UUID().uuidString) {
                try await tool.execute(argumentsJSON: "{}")
            }
        }
        #expect(ToolEnvelope.isError(external))
        #expect(backend.created.isEmpty)
    }

    @Test func listShowsWhichChatCreatedAChat() async throws {
        let creator = UUID()
        var made = chat("Spawned", daysAgo: 1)
        made.createdBy = creator
        let plain = chat("Plain", daysAgo: 2)
        let tool = ChatListTool(backend: FakeRelayBackend([made, plain]))
        let json = try await asNativeChat(UUID()) { try result(try await tool.execute(argumentsJSON: "{}")) }
        let rows = try #require(json["chats"] as? [[String: Any]])
        #expect(rows[0]["created_by"] as? String == creator.uuidString.lowercased())
        #expect(rows[1]["created_by"] == nil)
    }

    // MARK: - Projects

    private let kenseme = ChatRelayProjectInfo(id: UUID(), name: "Kenseme")
    private let blaze = ChatRelayProjectInfo(id: UUID(), name: "Blaze")

    private func projectBackend(_ chats: [ChatRelayChatInfo] = []) -> FakeRelayBackend {
        let backend = createBackend()
        backend.stored = chats
        backend.projectList = [kenseme, blaze]
        return backend
    }

    private func inProject(_ title: String, _ project: ChatRelayProjectInfo, daysAgo: Double = 0)
        -> ChatRelayChatInfo
    {
        var info = chat(title, daysAgo: daysAgo)
        info.projectId = project.id
        info.projectName = project.name
        return info
    }

    @Test func createInAnExistingProjectByNameOrId() async throws {
        let backend = projectBackend()
        let tool = ChatCreateTool(backend: backend)
        let byName = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"project":"  kenseme "}"#))
        }
        let byId = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"project":"\#(blaze.id.uuidString)"}"#))
        }
        #expect(backend.created.map(\.projectId) == [kenseme.id, blaze.id])
        #expect(byName["project_id"] as? String == kenseme.id.uuidString.lowercased())
        #expect(byName["project_name"] as? String == "Kenseme")
        #expect(byId["project_name"] as? String == "Blaze")
        #expect(backend.projectsCreated.isEmpty)
    }

    @Test func createWithoutAProjectHasNoProject() async throws {
        let backend = projectBackend()
        let json = try await asNativeChat(UUID()) {
            try result(try await ChatCreateTool(backend: backend).execute(argumentsJSON: "{}"))
        }
        #expect(backend.created.first?.projectId == nil)
        #expect(json["project_id"] == nil && json["project_name"] == nil)
    }

    @Test func createRefusesAnAmbiguousProject() async throws {
        let backend = projectBackend()
        backend.projectList.append(ChatRelayProjectInfo(id: UUID(), name: "KENSEME"))
        let out = try await asNativeChat(UUID()) {
            try await ChatCreateTool(backend: backend).execute(argumentsJSON: #"{"project":"Kenseme"}"#)
        }
        #expect(ToolEnvelope.isError(out))
        let message = ToolEnvelope.failureMessage(out)
        for project in backend.projectList where project.name.lowercased() == "kenseme" {
            #expect(message.contains(project.id.uuidString.lowercased()))
        }
        #expect(message.contains("No chat was created"))
        #expect(backend.created.isEmpty && backend.projectsCreated.isEmpty)
    }

    @Test func createRefusesAnUnknownProjectUnlessAskedToCreateIt() async throws {
        let backend = projectBackend()
        let tool = ChatCreateTool(backend: backend)
        let refused = try await asNativeChat(UUID()) {
            try await tool.execute(argumentsJSON: #"{"project":"Nowhere"}"#)
        }
        #expect(ToolEnvelope.isError(refused))
        #expect(ToolEnvelope.failureMessage(refused).contains("create_project"))
        #expect(backend.created.isEmpty && backend.projectsCreated.isEmpty)

        let made = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"project":" Nowhere ","create_project":true}"#))
        }
        #expect(backend.projectsCreated == ["Nowhere"])
        let project = try #require(backend.projectList.last)
        #expect(backend.created.first?.projectId == project.id)
        #expect(made["project_id"] as? String == project.id.uuidString.lowercased())
        #expect(made["project_name"] as? String == "Nowhere")

        // An existing project is used, not created again.
        _ = try await asNativeChat(UUID()) {
            try await tool.execute(argumentsJSON: #"{"project":"Blaze","create_project":true}"#)
        }
        #expect(backend.projectsCreated == ["Nowhere"])
        #expect(backend.created.last?.projectId == blaze.id)
    }

    @Test func aRefusedCreateLeavesNoNewProjectBehind() async throws {
        let args = #"{"agent":"Writer","project":"Fresh","create_project":true,"message":"go"}"#

        // The hourly limit is checked before the project is made.
        let limited = projectBackend()
        limited.createError = .rateLimited(limit: 10)
        let rateLimited = try await asNativeChat(UUID()) {
            try await ChatCreateTool(backend: limited).execute(argumentsJSON: args)
        }
        #expect(ToolEnvelope.isError(rateLimited))
        #expect(ToolEnvelope.failureMessage(rateLimited).contains("10 chats in the last hour"))
        #expect(limited.projectsCreated.isEmpty && limited.created.isEmpty && limited.sent.isEmpty)
        #expect(limited.projectList == [kenseme, blaze])

        // So is the agent.
        let noAgent = projectBackend()
        let unknownAgent = try await asNativeChat(UUID()) {
            try await ChatCreateTool(backend: noAgent).execute(
                argumentsJSON: #"{"agent":"Nobody","project":"Fresh","create_project":true}"#
            )
        }
        #expect(ToolEnvelope.failureMessage(unknownAgent).contains("No agent matches"))
        #expect(noAgent.projectsCreated.isEmpty && noAgent.created.isEmpty)

        // A refusal after the project exists rolls it back.
        struct Refused: Error {}
        let late = projectBackend()
        late.createFailure = Refused()
        let lateRefusal = try await asNativeChat(UUID()) {
            try await ChatCreateTool(backend: late).execute(argumentsJSON: args)
        }
        #expect(ToolEnvelope.isError(lateRefusal))
        #expect(late.projectsCreated == ["Fresh"])
        #expect(late.projectsDiscarded.count == 1)
        #expect(late.projectList == [kenseme, blaze])
        #expect(late.created.isEmpty && late.sent.isEmpty)

        // An existing project is never discarded.
        let existing = projectBackend()
        existing.createFailure = Refused()
        _ = try await asNativeChat(UUID()) {
            try await ChatCreateTool(backend: existing).execute(
                argumentsJSON: #"{"project":"Blaze","create_project":true}"#
            )
        }
        #expect(existing.projectsDiscarded.isEmpty && existing.projectList == [kenseme, blaze])
    }

    @Test func createValidatesProjectArguments() async throws {
        let backend = projectBackend()
        let tool = ChatCreateTool(backend: backend)
        try await asNativeChat(UUID()) {
            for json in [#"{"project":"  "}"#, #"{"project":4}"#, #"{"project":"Blaze","create_project":"yes"}"#] {
                let out = try await tool.execute(argumentsJSON: json)
                #expect(ToolEnvelope.isError(out), "\(json)")
            }
        }
        #expect(backend.created.isEmpty)
    }

    @Test func setProjectPutsMovesAndRemoves() async throws {
        let docs = chat("Docs")
        let backend = projectBackend([docs])
        let tool = ChatSetProjectTool(backend: backend)

        let put = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"to":"docs","project":"Kenseme"}"#))
        }
        #expect(put["ok"] as? Bool == true && put["changed"] as? Bool == true)
        #expect(put["chat_id"] as? String == docs.id.uuidString.lowercased())
        #expect(put["title"] as? String == "Docs")
        #expect(put["project_id"] as? String == kenseme.id.uuidString.lowercased())
        #expect(put["project_name"] as? String == "Kenseme")

        let again = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"to":"Docs","project":"Kenseme"}"#))
        }
        #expect(again["changed"] as? Bool == false)
        #expect(backend.projectCalls.count == 1)

        let moved = try await asNativeChat(UUID()) {
            try result(
                try await tool.execute(
                    argumentsJSON: #"{"to":"\#(docs.id.uuidString)","project":"\#(blaze.id.uuidString)"}"#
                )
            )
        }
        #expect(moved["project_name"] as? String == "Blaze" && moved["changed"] as? Bool == true)

        let removed = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"to":"Docs"}"#))
        }
        #expect(removed["changed"] as? Bool == true)
        #expect(removed["project_id"] is NSNull && removed["project_name"] is NSNull)
        #expect(backend.projectCalls.last?.project == nil)

        let nullProject = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"to":"Docs","project":null}"#))
        }
        #expect(nullProject["changed"] as? Bool == false)
        #expect(backend.projectCalls.count == 3)
    }

    @Test func setProjectCanTargetTheCallingChatAndSkipsArchivedOnes() async throws {
        let me = chat("Me")
        let old = chat("Old", archived: true)
        let backend = projectBackend([me, old])
        let tool = ChatSetProjectTool(backend: backend)
        let json = try await asNativeChat(me.id) {
            try result(try await tool.execute(argumentsJSON: #"{"to":"Me","project":"Blaze"}"#))
        }
        #expect(json["changed"] as? Bool == true)
        #expect(backend.projectCalls.first?.chat == me.id)
        let archived = try await asNativeChat(me.id) {
            try await tool.execute(argumentsJSON: #"{"to":"Old","project":"Blaze"}"#)
        }
        #expect(ToolEnvelope.failureMessage(archived).contains("No active chat"))
        #expect(backend.projectCalls.count == 1)
    }

    @Test func setProjectRefusesUnknownAmbiguousAndBadInput() async throws {
        let first = chat("Twin", daysAgo: 1)
        let second = chat("twin", daysAgo: 2)
        let backend = projectBackend([first, second, chat("Docs")])
        let tool = ChatSetProjectTool(backend: backend)
        try await asNativeChat(UUID()) {
            let twin = try await tool.execute(argumentsJSON: #"{"to":"Twin","project":"Blaze"}"#)
            #expect(ToolEnvelope.failureMessage(twin).contains(first.id.uuidString.lowercased()))
            let missingChat = try await tool.execute(argumentsJSON: #"{"to":"Nope","project":"Blaze"}"#)
            #expect(ToolEnvelope.isError(missingChat))
            let unknown = try await tool.execute(argumentsJSON: #"{"to":"Docs","project":"Nowhere"}"#)
            #expect(ToolEnvelope.failureMessage(unknown).contains("create_project"))
            #expect(ToolEnvelope.failureMessage(unknown).contains("Nothing was changed"))
            for json in [
                "{}", #"{"to":"  "}"#, #"{"to":"Docs","project":""}"#, #"{"to":"Docs","project":3}"#,
                #"{"to":"Docs","project":"Blaze","create_project":"yes"}"#,
            ] {
                let out = try await tool.execute(argumentsJSON: json)
                #expect(ToolEnvelope.isError(out), "\(json)")
            }
        }
        #expect(backend.projectCalls.isEmpty && backend.projectsCreated.isEmpty)

        let ambiguousProject = projectBackend([chat("Docs")])
        ambiguousProject.projectList.append(ChatRelayProjectInfo(id: UUID(), name: "BLAZE"))
        let out = try await asNativeChat(UUID()) {
            try await ChatSetProjectTool(backend: ambiguousProject)
                .execute(argumentsJSON: #"{"to":"Docs","project":"blaze"}"#)
        }
        #expect(ToolEnvelope.failureMessage(out).contains("2 projects are named"))
        #expect(ambiguousProject.projectCalls.isEmpty)
    }

    @Test func setProjectCreatesAMissingProjectOnRequest() async throws {
        let docs = chat("Docs")
        let backend = projectBackend([docs])
        let json = try await asNativeChat(UUID()) {
            try result(
                try await ChatSetProjectTool(backend: backend)
                    .execute(argumentsJSON: #"{"to":"Docs","project":"Fresh","create_project":true}"#)
            )
        }
        #expect(backend.projectsCreated == ["Fresh"])
        #expect(json["project_name"] as? String == "Fresh" && json["changed"] as? Bool == true)
        #expect(backend.projectCalls.first?.project == backend.projectList.last?.id)
    }

    @Test func setProjectNeedsAChat() async throws {
        let backend = projectBackend([chat("Docs")])
        let tool = ChatSetProjectTool(backend: backend)
        let bare = try await tool.execute(argumentsJSON: #"{"to":"Docs","project":"Blaze"}"#)
        #expect(ToolEnvelope.failureMessage(bare).contains("no chat context"))
        let external = try await ChatExecutionContext.$isExternalSurface.withValue(true) {
            try await ChatExecutionContext.$currentSessionId.withValue(UUID().uuidString) {
                try await tool.execute(argumentsJSON: #"{"to":"Docs","project":"Blaze"}"#)
            }
        }
        #expect(ToolEnvelope.isError(external))
        #expect(backend.projectCalls.isEmpty)
    }

    @Test func listShowsProjectsAndFiltersByThem() async throws {
        let a = inProject("A", kenseme, daysAgo: 1)
        let b = inProject("B", blaze, daysAgo: 2)
        let c = chat("C", daysAgo: 3)
        let backend = projectBackend([a, b, c])
        let tool = ChatListTool(backend: backend)
        let all = try await asNativeChat(UUID()) { try result(try await tool.execute(argumentsJSON: "{}")) }
        let rows = try #require(all["chats"] as? [[String: Any]])
        #expect(rows.map { $0["project"] as? String } == ["Kenseme", "Blaze", nil])

        let byName = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"project":" kenseme"}"#))
        }
        #expect((byName["chats"] as? [[String: Any]])?.map { $0["title"] as? String } == ["A"])
        let byId = try await asNativeChat(UUID()) {
            try result(try await tool.execute(argumentsJSON: #"{"project":"\#(blaze.id.uuidString)"}"#))
        }
        #expect((byId["chats"] as? [[String: Any]])?.map { $0["title"] as? String } == ["B"])
        #expect(byId["total_matching"] as? Int == 1)

        let unknown = try await asNativeChat(UUID()) {
            try await tool.execute(argumentsJSON: #"{"project":"Nowhere"}"#)
        }
        #expect(ToolEnvelope.isError(unknown))
        #expect(!ToolEnvelope.failureMessage(unknown).contains("create_project"))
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
        for name in ["chat_archive", "chat_unarchive", "chat_create", "chat_set_project"] {
            #expect(ToolRegistry.externallyDeniedToolNames.contains(name))
            #expect(ExternalMCPToolPolicy.externalMCPDenialMessage(for: name) != nil)
            #expect(!ExternalMCPToolPolicy.isToolVisibleToExternalMCP(name: name, enabled: true))
        }
        #expect(ExternalMCPToolPolicy.externalMCPDenialMessage(for: "chat_send") != nil)
        #expect(!ExternalMCPToolPolicy.isToolVisibleToExternalMCP(name: "chat_list", enabled: true))
    }

    @Test func externalSurfacesStayDeniedUnlessItIsAVerifiedHarnessChat() async throws {
        try await ChatExecutionContext.$isExternalSurface.withValue(true) {
            #expect(ToolRegistry.isDeniedForCurrentSurface("chat_send"))
            #expect(ToolRegistry.isDeniedForCurrentSurface("chat_list"))
            #expect(ToolRegistry.isDeniedForCurrentSurface("chat_hold"))
            #expect(ToolRegistry.isDeniedForCurrentSurface("chat_archive"))
            #expect(ToolRegistry.isDeniedForCurrentSurface("chat_unarchive"))
            #expect(ToolRegistry.isDeniedForCurrentSurface("chat_create"))
            #expect(ToolRegistry.isDeniedForCurrentSurface("chat_set_project"))
            try await ChatExecutionContext.$harnessChatId.withValue(UUID()) {
                #expect(!ToolRegistry.isDeniedForCurrentSurface("chat_send"))
                #expect(!ToolRegistry.isDeniedForCurrentSurface("chat_hold"))
                #expect(!ToolRegistry.isDeniedForCurrentSurface("chat_archive"))
                #expect(!ToolRegistry.isDeniedForCurrentSurface("chat_create"))
                #expect(!ToolRegistry.isDeniedForCurrentSurface("chat_set_project"))
                // The carve-out is only for the two chat tools.
                #expect(ToolRegistry.isDeniedForCurrentSurface("file_write"))
            }
        }
    }

    @Test func bothToolsAreRegisteredBuiltIns() {
        let names = Set(ToolRegistry.makeBuiltInToolSet().builtIns.map(\.name))
        #expect(
            names.isSuperset(of: [
                "chat_list", "chat_send", "chat_hold", "chat_archive", "chat_unarchive", "chat_create",
                "chat_set_project",
            ])
        )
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
            #expect(ChatArchiveTool().defaultPermissionPolicy == .ask)
            #expect(ChatUnarchiveTool().defaultPermissionPolicy == .ask)
            #expect(ChatCreateTool().defaultPermissionPolicy == .ask)
            #expect(ChatSetProjectTool().defaultPermissionPolicy == .ask)
        }
        await withSetting(true) {
            #expect(ChatSendTool().defaultPermissionPolicy == .auto)
            #expect(ChatListTool().defaultPermissionPolicy == .auto)
            #expect(ChatHoldTool().defaultPermissionPolicy == .auto)
            #expect(ChatArchiveTool().defaultPermissionPolicy == .auto)
            #expect(ChatUnarchiveTool().defaultPermissionPolicy == .auto)
            #expect(ChatCreateTool().defaultPermissionPolicy == .auto)
            #expect(ChatSetProjectTool().defaultPermissionPolicy == .auto)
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
                #expect(
                    resolved.isDisjoint(with: [
                        "chat_list", "chat_send", "chat_hold", "chat_archive", "chat_unarchive", "chat_create",
                        "chat_set_project",
                    ])
                )
                let surface = HarnessToolSurface.names(agentId: agent.id, allowsConfigWrites: false)
                #expect(
                    surface.isDisjoint(with: [
                        "chat_list", "chat_send", "chat_hold", "chat_archive", "chat_unarchive", "chat_create",
                        "chat_set_project",
                    ])
                )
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
                #expect(
                    resolved.isSuperset(of: [
                        "chat_list", "chat_send", "chat_hold", "chat_archive", "chat_unarchive", "chat_create",
                        "chat_set_project",
                    ])
                )

                let surface = HarnessToolSurface.names(agentId: agent.id, allowsConfigWrites: false)
                #expect(
                    surface.isSuperset(of: [
                        "chat_list", "chat_send", "chat_hold", "chat_archive", "chat_unarchive", "chat_create",
                        "chat_set_project",
                    ])
                )

                // The default agent (the Orchestrator) gets them too.
                let defaultSurface = HarnessToolSurface.names(
                    agentId: Agent.defaultId,
                    allowsConfigWrites: false
                )
                #expect(
                    defaultSurface.isSuperset(of: [
                        "chat_list", "chat_send", "chat_hold", "chat_archive", "chat_unarchive",
                    ])
                )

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
                #expect(HarnessGrantStore.agentPolicyAllows(grant, toolName: "chat_archive"))
                #expect(HarnessGrantStore.agentPolicyAllows(grant, toolName: "chat_create"))
                #expect(HarnessGrantStore.agentPolicyAllows(grant, toolName: "chat_set_project"))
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

    @Test func archivedChatsAreListableButNotAddressable() {
        let archived = ChatSessionData(source: .imported, archived: true)
        let teammate = ChatSessionData(
            source: .chat,
            archived: true,
            workspace: WorkspaceSessionContext(workspaceId: "ws", agentAddress: "0xabc")
        )
        #expect(Set(LiveChatRelayToolBackend.listableSessions([archived, teammate]).map(\.id)) == [archived.id])
        #expect(ids([archived]).isEmpty)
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

    @Test("chats of a more trusted agent can't be changed, and it can't be started empty")
    func higherAgentsAreRefused() async throws {
        let target = chat("Trusted")
        let backend = FakeRelayBackend([target])
        let agent = UUID()
        backend.chatAgents[target.id] = agent
        backend.agentList = [ChatRelayAgentInfo(id: agent, name: "Boss", isHarnessAgent: true)]
        backend.higherAgents = [agent]
        let caller = UUID()
        let results = try await asHarnessChat(caller) {
            [
                try await ChatArchiveTool(backend: backend).execute(argumentsJSON: #"{"to":"Trusted"}"#),
                try await ChatSetProjectTool(backend: backend).execute(argumentsJSON: #"{"to":"Trusted"}"#),
                try await ChatCreateTool(backend: backend).execute(argumentsJSON: #"{"agent":"Boss"}"#),
            ]
        }
        for result in results { #expect(result.contains("higher trust level"), "\(result)") }
        #expect(backend.archiveCalls.isEmpty)
        #expect(backend.projectCalls.isEmpty)
        #expect(backend.created.isEmpty)
        // With a message the chat is made, and the relay holds the message.
        backend.queueAs = (1, .approval)
        let created = try await asHarnessChat(caller) {
            try await ChatCreateTool(backend: backend).execute(argumentsJSON: #"{"agent":"Boss","message":"hi"}"#)
        }
        #expect(created.contains("Held, not lost"))
        #expect(backend.sent.count == 1)
    }
}
