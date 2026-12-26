//
//  ChatMessagesAPI.swift
//  osaurus
//
//  The live routes of a chat, for the owner's phone (docs/CHAT_MESSAGES.md):
//
//  - `POST /chats/{id}/messages`: hands the Mac a message, busy or not.
//  - `GET /chats/{id}/messages`: what waits, runs and recently finished.
//  - `DELETE /chats/{id}/messages/{client id}`: takes back a waiting one.
//  - `POST /chats/{id}/stop`: stops the running reply.
//
//  `ChatsAPI` routes the requests here, `ChatMessageQueue` does the work.
//  `GET /chats/{id}/events` is in `ChatEventHub`.
//

import Foundation
import NIOHTTP1
import os

enum ChatMessagesAPI {
    /// The one switch of the phone's message queue. While it is false the
    /// routes above and `/events` answer as unknown ones do, `features`
    /// doesn't list `chat_messages`, chat rows say nothing of replies, and no
    /// saved message is read or sent.
    static let phoneMessageQueueIsReleased = false

    static var isAvailable: Bool {
        #if DEBUG
            if let forced = availabilityForTesting.withLock({ $0 }) { return forced }
        #endif
        return phoneMessageQueueIsReleased
    }

    #if DEBUG
        static let availabilityForTesting = OSAllocatedUnfairLock<Bool?>(initialState: nil)

        @MainActor
        static func withAvailability(
            _ available: Bool,
            _ body: @MainActor () async throws -> Void
        ) async rethrows {
            let before = availabilityForTesting.withLock { $0 }
            availabilityForTesting.withLock { $0 = available }
            defer { availabilityForTesting.withLock { $0 = before } }
            try await body()
        }
    #endif

    static let maxReasoningBytes = 64
    /// The most finished messages `GET` lists.
    static let maxListedFinished = 100

    // MARK: - Refusals

    struct Refusal: Error, Equatable, Sendable {
        let status: HTTPResponseStatus
        let code: String
        let message: String
        var item: Int?

        static func invalid(_ message: String) -> Refusal {
            Refusal(status: .badRequest, code: "invalid_request", message: message)
        }

        static let chatNotFound = Refusal(
            status: .notFound,
            code: "chat_not_found",
            message: "No chat with that id."
        )
        static let messageNotFound = Refusal(
            status: .notFound,
            code: "message_not_found",
            message: "No message with that client_message_id."
        )
        static let idConflict = Refusal(
            status: .conflict,
            code: "message_id_conflict",
            message: "That client_message_id was already used for a different message."
        )
        static let deleted = Refusal(
            status: .gone,
            code: "message_deleted",
            message: "That message was taken back. Send it with a new client_message_id."
        )
        static let started = Refusal(
            status: .conflict,
            code: "message_started",
            message: "The message is already in the chat."
        )
        static let tooLong = Refusal(
            status: .payloadTooLarge,
            code: "message_too_long",
            message: "text can be at most \(ChatMessageBatch.maxTextBytes) bytes."
        )
        static let queueFull = Refusal(
            status: .tooManyRequests,
            code: "queue_full",
            message: "\(ChatMessageQueue.maxQueued) messages already wait in this chat."
        )
        static let attachmentStorageFull = Refusal(
            status: .tooManyRequests,
            code: "attachment_storage_full",
            message: "Waiting messages already hold the most attachments this Mac keeps."
        )
        static let storageFailed = Refusal(
            status: .internalServerError,
            code: "storage_failed",
            message: "The message could not be saved, so it was not queued. Send it again."
        )
        static let deleteFailed = Refusal(
            status: .internalServerError,
            code: "storage_failed",
            message: "The change could not be saved, so the message still waits. Try again."
        )
        static let unreadable = Refusal(
            status: .internalServerError,
            code: "storage_failed",
            message: "This Mac can't read the chat's saved messages now. Nothing was changed. Try again."
        )
        static let modelNotFound = Refusal(
            status: .badRequest,
            code: "model_not_found",
            message: "This Mac has no such model."
        )
        static let builtInAgent = Refusal(
            status: .forbidden,
            code: "built_in_agent_not_exposable",
            message: "This agent's chats are only available inside the Osaurus app."
        )
        static let keyNotAccepted = Refusal(
            status: .forbidden,
            code: "key_not_accepted",
            message: "The access key is not on this Mac's own list, or was revoked. Create one on this Mac."
        )
        static let keyListUnreadable = Refusal(
            status: .serviceUnavailable,
            code: "key_list_unreadable",
            message: "This Mac can't read its list of access keys now. Nothing was done. Try again."
        )
        static let secretsUnreadable = Refusal(
            status: .serviceUnavailable,
            code: "secrets_unreadable",
            message: "This Mac can't read one of the agent's stored secrets now, so it can't mask it. Try again."
        )
        static let hostedElsewhere = Refusal(
            status: .conflict,
            code: ChatMessageRecord.Reason.hostedElsewhere.rawValue,
            message: "Another of your Macs answers this chat. Do this there."
        )
        static let tooManyStreams = Refusal(
            status: .tooManyRequests,
            code: "too_many_streams",
            message: "Too many event streams are open."
        )

        /// Why a message could not be sent, as an answer to its request.
        init(_ reason: ChatMessageRecord.Reason) {
            switch reason {
            case .hostedElsewhere:
                self.init(
                    status: .conflict,
                    code: reason.rawValue,
                    message: "Another of your Macs answers this chat. Send the message there."
                )
            case .notSupportedForCoder:
                self.init(
                    status: .badRequest,
                    code: reason.rawValue,
                    message: "model and reasoning can't be set for a message to a Claude Code chat."
                )
            default:
                self.init(
                    status: .badRequest,
                    code: reason.rawValue,
                    message: "That is a setting of the chat on the Mac, not a message to the agent."
                )
            }
        }

        init(_ refusal: RequestAttachments.Refusal) {
            self.init(status: refusal.status, code: refusal.code, message: refusal.message, item: refusal.item)
        }

        init(status: HTTPResponseStatus, code: String, message: String, item: Int? = nil) {
            (self.status, self.code, self.message, self.item) = (status, code, message, item)
        }

        var reply: ChatsAPI.Reply {
            let type: String
            switch status.code {
            case 404, 410: type = "not_found_error"
            case 409: type = "conflict_error"
            case 429: type = "rate_limit_error"
            case 500...: type = "server_error"
            default: type = "invalid_request_error"
            }
            var error: [String: Any] = ["code": code, "message": message, "type": type]
            if let item { error["item"] = item }
            return .json(["error": error], status: status)
        }
    }

    // MARK: - Bodies

    struct Body: Sendable {
        var client: UUID
        var text: String
        var model: String?
        var reasoning: String?
        var items: [RequestAttachments.CheckedItem]
        /// The reply the message interrupts.
        var interrupts: UUID?
    }

    static func parse(_ body: Data) throws(Refusal) -> Body {
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            throw .invalid("Expected a JSON object with client_message_id and text.")
        }
        func string(_ key: String) throws(Refusal) -> String? {
            guard let raw = object[key], !(raw is NSNull) else { return nil }
            guard let text = raw as? String else { throw .invalid("\(key) must be a string.") }
            return text
        }
        guard let client = try string("client_message_id").flatMap(UUID.init(uuidString:)) else {
            throw .invalid("client_message_id must be a UUID.")
        }
        guard let text = try string("text") else { throw .invalid("text is required.") }
        guard text.utf8.count <= ChatMessageBatch.maxTextBytes else { throw .tooLong }
        let model = try string("model")
        let reasoning = try string("reasoning")
        for (key, value) in [("model", model), ("reasoning", reasoning)] {
            guard value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true else {
                throw .invalid("\(key) must not be empty.")
            }
        }
        guard reasoning.map({ $0.utf8.count <= maxReasoningBytes }) ?? true else {
            throw .invalid("reasoning is too long.")
        }
        var interrupts: UUID?
        if let raw = object["interrupt"], !(raw is NSNull) {
            guard let named = (raw as? [String: Any])?["reply_id"] as? String, let id = UUID(uuidString: named) else {
                throw .invalid("interrupt must be {\"reply_id\": \"<reply id>\"}.")
            }
            interrupts = id
        }
        let items: [RequestAttachments.CheckedItem]
        do {
            items = try RequestAttachments.check(object[RequestAttachments.field])
        } catch {
            throw (error as? RequestAttachments.Refusal).map(Refusal.init) ?? unreadableAttachments
        }
        guard !items.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw .invalid("The message is empty.")
        }
        return Body(
            client: client,
            text: text,
            model: model,
            reasoning: reasoning,
            items: items,
            interrupts: interrupts
        )
    }

    private static let unreadableAttachments = Refusal(
        status: .badRequest,
        code: "invalid_attachment",
        message: "The attachments can't be read."
    )

    /// What makes two requests the same message: everything but `interrupt`.
    static func digest(of body: Body) -> String {
        var parts = [body.text, body.model, body.reasoning].map { $0.map { Data($0.utf8) } }
        for item in body.items {
            switch item {
            case .image(let data, _): parts.append(data)
            case .document(let filename, let fileExtension, let data):
                parts += [Data(filename.utf8), Data(fileExtension.utf8), data]
            }
        }
        return RequestDigest.of(parts)
    }

    // MARK: - Checks

    /// The chat's metadata when the owner can write in it from the phone. A
    /// teammate's chat is not the owner's to continue.
    @MainActor
    static func chat(_ id: UUID) async -> ChatSessionData? {
        if let listed = ChatSessionsManager.shared.session(for: id) {
            return listed.workspace == nil ? listed : nil
        }
        return await ChatsAPI.listedChat(id).flatMap { $0.workspace == nil ? $0 : nil }
    }

    /// Why a new message can't be taken at all.
    @MainActor
    static func refusal(
        for submission: ChatMessageQueue.Submission,
        in chat: ChatSessionData
    ) async -> Refusal? {
        let agentId = chat.agentId ?? Agent.defaultId
        // The Default agent is the owner's own to use, as in `/run`.
        if agentId != Agent.defaultId,
            Agent.rejectBuiltInForExternalSurface(agentId, source: "http/chats/messages") != nil
        {
            return .builtInAgent
        }
        let reason = permanentRefusal(
            text: submission.attachments == 0 ? submission.text : "",
            choosesModel: submission.model != nil || submission.reasoning != nil,
            in: chat
        )
        if let reason { return Refusal(reason) }
        if let model = submission.model,
            ChatSession.resolvePickerModelId(model, in: await ModelPickerItemCache.shared.currentItems()) == nil
        {
            return .modelNotFound
        }
        return nil
    }

    /// Why a message can never be sent into the chat as it is now.
    @MainActor
    static func permanentRefusal(
        text: String,
        choosesModel: Bool,
        in chat: ChatSessionData
    ) -> ChatMessageRecord.Reason? {
        let harness = AgentManager.shared.effectiveHarness(for: chat.agentId ?? Agent.defaultId)
        let refusal = DispatchSessionContinuation.sendRefusal(
            prompt: text,
            harness: harness,
            hostDeviceElsewhere: DispatchSessionContinuation.hostDeviceElsewhere(chat.hostDevice),
            localModelBusy: false,
            onboarding: false
        )
        if let reason = refusal.flatMap(ChatMessageRecord.Reason.init(permanent:)) { return reason }
        return harness != nil && choosesModel ? .notSupportedForCoder : nil
    }

    // MARK: - Handling

    /// `number` is the request's place in line (`ChatMessageArrivals`), given
    /// back here however it ends. Runs off the main actor: a body can hold
    /// megabytes of files.
    static func post(
        _ data: Data,
        to chat: UUID,
        number: Int64,
        external: Bool,
        key: ChatMessageKey? = nil
    ) async -> ChatsAPI.Reply {
        let result = await accept(data, for: chat, number: number, external: external, key: key)
        ChatMessageArrivals.shared.finish(number, chat: chat)
        switch result {
        case .success(let reply): return reply
        case .failure(let refusal):
            await ChatMessageQueue.shared.arrivalEnded(chat: chat)
            return refusal.reply
        }
    }

    private static func accept(
        _ data: Data,
        for chat: UUID,
        number: Int64,
        external: Bool,
        key: ChatMessageKey?
    ) async -> Result<ChatsAPI.Reply, Refusal> {
        let body: Body
        do { body = try parse(data) } catch { return .failure(error) }
        // The gate goes by the signature, which a key made on another Mac of
        // the owner's has too. Its message would only fail when its turn came.
        if let state = key?.state, state != .active, state != .unknown { return .failure(.keyNotAccepted) }
        let submission = ChatMessageQueue.Submission(
            chat: chat,
            client: body.client,
            number: number,
            digest: digest(of: body),
            text: body.text,
            model: body.model,
            reasoning: body.reasoning,
            attachments: body.items.count,
            pictures: body.items.filter(\.isPicture).count,
            attachmentBytes: body.items.reduce(0) { $0 + $1.byteCount },
            external: external,
            key: key
        )
        let queue = await ChatMessageQueue.shared
        switch await queue.admit(submission) {
        case .refused(let refusal): return .failure(refusal)
        case .known(let record):
            // It adds nothing, so it holds nobody up: maybe the very message
            // it repeats.
            ChatMessageArrivals.shared.finish(number, chat: chat)
            await queue.arrivalEnded(chat: chat)
            return .success(await answer(record, in: chat, duplicate: true, interrupting: body.interrupts))
        case .new: break
        }
        var attachments: [Attachment] = []
        var encoded: Data?
        if !body.items.isEmpty {
            do {
                attachments = try await RequestAttachments.attachments(from: body.items)
                encoded = try ChatMessageStore.encode(attachments)
            } catch {
                await queue.abandon(submission)
                return .failure((error as? RequestAttachments.Refusal).map(Refusal.init) ?? unreadableAttachments)
            }
        }
        switch await queue.accept(submission, attachments: attachments, encoded: encoded) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let record):
            return .success(await answer(record, in: chat, duplicate: false, interrupting: body.interrupts))
        }
    }

    /// The `202`. Interrupts first, and only for a message that still waits
    /// and isn't being handed over: a resend must not stop the reply to
    /// itself.
    @MainActor
    private static func answer(
        _ accepted: ChatMessageRecord,
        in chat: UUID,
        duplicate: Bool,
        interrupting replyId: UUID?
    ) -> ChatsAPI.Reply {
        let queue = ChatMessageQueue.shared
        func record() -> ChatMessageRecord {
            queue.currentMessages(in: chat).first { $0.id == accepted.id } ?? accepted
        }
        var interrupted = false
        if let replyId, record().status == .queued, !queue.isBeingTaken(accepted.id, in: chat) {
            interrupted = ChatReplies.stop(in: chat, replyId: replyId).stopped
        }
        let current = record()
        let object = self.object(for: current, in: chat)
        let body: [String: Any] = [
            "client_message_id": current.clientId.uuidString,
            "message_id": current.id.uuidString,
            "status": current.status == .queued ? "queued" : "started",
            "queue_position": object["queue_position"] ?? NSNull(),
            "queue_reason": object["queue_reason"] ?? NSNull(),
            "duplicate": duplicate,
            "interrupted": interrupted,
            "message": object,
        ]
        return .json(body, status: .accepted)
    }

    /// Also those of a chat that is gone, whose text is nowhere else.
    @MainActor
    private static func canShowMessages(of id: UUID) async -> Bool {
        if await chat(id) != nil { return true }
        let queue = ChatMessageQueue.shared
        if await queue.messages(in: id).contains(where: \.isUndelivered) { return true }
        // Some may have been among those that can't be read, or were set aside.
        return queue.unreadable(in: id) != nil || queue.setAsideAt[id] != nil
    }

    @MainActor
    static func list(_ id: UUID) async -> ChatsAPI.Reply {
        guard await canShowMessages(of: id) else { return Refusal.chatNotFound.reply }
        guard await ChatMessageQueue.shared.isReadable(id) else { return Refusal.unreadable.reply }
        _ = await ChatMessageQueue.shared.messages(in: id)
        let reply = ChatReplies.current(in: id)
        return .json([
            "messages": listed(in: id),
            "set_aside_at": orNull(setAsideAt(id)),
            "replying": reply != nil,
            "reply_id": orNull(reply?.id?.uuidString),
        ])
    }

    static func delete(_ client: UUID, in id: UUID) async -> ChatsAPI.Reply {
        guard await canShowMessages(of: id) else { return Refusal.chatNotFound.reply }
        switch await ChatMessageQueue.shared.delete(client: client, in: id) {
        case .deleted: return .json(["deleted": true])
        case .started: return Refusal.started.reply
        case .unknown: return Refusal.messageNotFound.reply
        case .unreadable: return Refusal.unreadable.reply
        case .failed: return Refusal.deleteFailed.reply
        }
    }

    /// Body: nothing, or `{"reply_id": "<reply id>"}`.
    @MainActor
    static func stop(_ id: UUID, body: Data) async -> ChatsAPI.Reply {
        var replyId: UUID?
        if !body.isEmpty {
            let malformed = Refusal.invalid("Expected no body or {\"reply_id\": \"<reply id>\"}.").reply
            guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
                return malformed
            }
            if let raw = object["reply_id"], !(raw is NSNull) {
                guard let named = (raw as? String).flatMap(UUID.init(uuidString:)) else { return malformed }
                replyId = named
            }
        }
        guard await chat(id) != nil else { return Refusal.chatNotFound.reply }
        let result = ChatReplies.stop(in: id, replyId: replyId)
        return .json([
            "stopped": result.stopped, "reply_id": orNull(result.replyId?.uuidString), "stale": result.stale,
        ])
    }

    // MARK: - Records

    /// When the owner last set the chat's unreadable messages aside.
    @MainActor
    static func setAsideAt(_ chat: UUID) -> String? {
        ChatMessageQueue.shared.setAsideAt[chat].map(ChatMetadataListing.formatDate)
    }

    /// The messages a client sees: all that wait or run and the newest
    /// finished, in order, and all that never reached the chat. Deleted ones are gone for it.
    @MainActor
    static func listed(in chat: UUID) -> [[String: Any]] {
        let records = ChatMessageQueue.shared.currentMessages(in: chat).filter { $0.status != .deleted }
        // One that never reached the chat is listed until it is sent or
        // taken back: its text is nowhere else.
        func isPast(_ record: ChatMessageRecord) -> Bool { record.status.isFinal && !record.isUndelivered }
        var surplus = records.filter(isPast).count - maxListedFinished
        return records.filter { record in
            guard surplus > 0, isPast(record) else { return true }
            surplus -= 1
            return false
        }
        .map { object(for: $0, in: chat) }
    }

    /// One message. The text only while the chat doesn't have it.
    @MainActor
    static func object(for record: ChatMessageRecord, in chat: UUID) -> [String: Any] {
        let ids = ["client_message_id": record.clientId.uuidString, "message_id": record.id.uuidString]
        guard record.status != .deleted else { return ids.merging(["status": "deleted"]) { id, _ in id } }
        let place = ChatMessageQueue.shared.place(of: record, in: chat)
        let waits = record.status == .queued
        return [
            "client_message_id": record.clientId.uuidString,
            "message_id": record.id.uuidString,
            "turn_id": orNull(waits ? nil : record.turnId?.uuidString),
            "status": record.status.rawValue,
            "reason": orNull(record.reason?.rawValue),
            "detail": orNull(record.detail),
            "queue_position": orNull(place?.position),
            "queue_reason": orNull(place?.reason.rawValue),
            "text": orNull(waits || record.turnId == nil ? record.text : nil),
            "attachments": record.attachmentCount,
            "created_at": ChatMetadataListing.formatDate(record.createdAt),
            "started_at": orNull(record.startedAt.map(ChatMetadataListing.formatDate)),
            "finished_at": orNull(record.finishedAt.map(ChatMetadataListing.formatDate)),
        ]
    }

    static func orNull(_ value: Any?) -> Any { value ?? NSNull() }
}

extension RequestAttachments.CheckedItem {
    var isPicture: Bool {
        if case .image = self { return true }
        return false
    }

    var byteCount: Int {
        switch self {
        case .image(let data, _), .document(_, _, let data): return data.count
        }
    }
}
