//
//  ChatMessageQueue.swift
//  osaurus
//
//  The owner's messages from the phone, waiting for their chats
//  (docs/CHAT_MESSAGES.md). A message is on disk before the phone hears it
//  is accepted. When its chat is free, everything that waits there becomes
//  one ordinary user turn (`ChatMessageBatch`), in arrival order, through
//  `HostTurnDelivery` like a relay message but ahead of those. The turn
//  carries the ids of its messages, so the stored transcript says which were
//  sent. A message's text is dropped only once that turn is stored, and one
//  whose reply may have used tools is never sent again.
//

import Foundation
import os

@MainActor
final class ChatMessageQueue {
    static let shared = ChatMessageQueue()

    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "chat.messages")

    // MARK: - Limits

    /// Messages one chat may have waiting.
    nonisolated static let maxQueued = 50
    /// Bytes of attachments files on disk, all chats together.
    nonisolated static let maxAttachmentBytes = 256 * 1024 * 1024
    /// How long a finished message's id is remembered.
    nonisolated static let retention: TimeInterval = 7 * 24 * 3600
    /// Finished messages remembered per chat; the oldest go first.
    nonisolated static let maxFinished = 2_000
    /// The longest a waiting message goes without being offered again. The
    /// events that free a chat normally come first.
    static let retryInterval: TimeInterval = 30
    /// How soon a turn not yet found in the stored transcript is looked for
    /// again.
    static let confirmInterval: TimeInterval = 0.5
    /// How long a reply runs before it counts as one that may have used tools.
    static let actsAfter: TimeInterval = 2

    // MARK: - State

    private let store = ChatMessageStore.shared
    private let arrivals = ChatMessageArrivals.shared
    private var chats: [UUID: [ChatMessageRecord]] = [:]
    private var loading: Task<Void, Never>?
    private var isLoaded = false
    /// Chats read from disk whose messages haven't been compared with the
    /// stored transcript yet. Nothing is sent to them before.
    private var unchecked: Set<UUID> = []
    private var checking: Set<UUID> = []
    /// Accepted messages whose save hasn't returned.
    private var unsaved: Set<UUID> = []
    /// The turn each chat is being offered now.
    private var offers: [UUID: Offer] = [:]
    /// Attachments read back for the next message of a chat.
    private var attachments: [UUID: [Attachment]] = [:]
    /// Chats whose attachments are being read back.
    private var reading: Set<UUID> = []
    /// Turns being looked for in the stored transcript.
    private var confirming: Set<UUID> = []
    private var accepting: [Key: [CheckedContinuation<Void, Never>]] = [:]
    private var acceptingBytes = 0
    private var retryTask: Task<Void, Never>?
    private var retryFires = Date.distantFuture
    /// The clock behind every stored time and the retention.
    var now: () -> Date = { Date() }

    private struct Offer {
        let messages: [UUID]
        let ticket: HostTurnTicket
    }

    private struct Key: Hashable {
        let chat: UUID
        let client: UUID
    }

    private init() {}

    // MARK: - Loading

    /// Reads the saved messages and sends those still waiting. Idempotent.
    func start() {
        guard loading == nil else { return }
        loading = Task { @MainActor in
            if StorageEncryptionPolicy.shared.isEncryptionEnabled {
                try? await StorageKeyManager.shared.prewarmCurrentKeyOffCooperativeExecutor()
            }
            let saved = await store.load()
            arrivals.skip(past: saved.values.joined().map(\.sequence).max() ?? 0)
            for (chat, records) in saved {
                chats[chat] = records.sorted { $0.sequence < $1.sequence }
                if records.contains(where: { !$0.status.isFinal || $0.text != nil }) { unchecked.insert(chat) }
                prune(chat)
            }
            isLoaded = true
            retry()
        }
    }

    private func loaded() async {
        start()
        await loading?.value
    }

    /// Compares messages read from disk with the stored transcript: one
    /// whose turn is there was sent, whatever this file says, and its reply
    /// ended with the app at the latest.
    private func check(_ chat: UUID) {
        guard checking.insert(chat).inserted else { return }
        Task { @MainActor in
            let stored = await HostTurnDelivery.stored(chat)
            checking.remove(chat)
            guard unchecked.contains(chat) else { return }
            switch stored {
            case .unreadable: return scheduleRetry()
            case .missing: return chatDeleted(chat)
            case .found(let session):
                for record in chats[chat] ?? [] where !record.status.isFinal || record.text != nil {
                    settle(record.id, in: chat, from: session.turns)
                }
            }
            unchecked.remove(chat)
            save(chat)
            drain(chat)
        }
    }

    /// Brings a message in line with the transcript `turns`, when no reply to
    /// it runs.
    private func settle(_ id: UUID, in chat: UUID, from turns: [ChatTurnData]) {
        let turn = turns.first { $0.holds(phoneMessage: id) }
        update(id, in: chat) { record in
            guard turn != nil || record.status.isFinal || record.confirmed || record.mayHaveActed else {
                // Its turn never reached the store, so nothing came of it.
                record.status = .queued
                record.turnId = nil
                record.startedAt = nil
                return
            }
            Self.dropPayload(&record)
            guard !record.status.isFinal else { return }
            record.turnId = turn?.id ?? record.turnId
            record.startedAt = record.startedAt ?? record.createdAt
            switch turn.flatMap({ Self.replyEnd(of: $0.id, in: turns) }) {
            case .ended(let reply):
                record.status = reply.status
                record.reason = reply.reason
            case .cutOff, nil:
                record.status = .failed
                record.reason = .interrupted
            }
            record.finishedAt = now()
        }
        dropUnownedFiles(in: chat)
    }

    enum StoredReply: Equatable {
        case ended(ChatReplyEnd)
        case cutOff
    }

    /// What the transcript says of the reply to the user turn `id`; nil when
    /// the turn isn't there.
    nonisolated static func replyEnd(of id: UUID, in turns: [ChatTurnData]) -> StoredReply? {
        guard let start = turns.firstIndex(where: { $0.id == id }) else { return nil }
        let reply = turns[(start + 1)...].prefix { $0.role != .user }.filter { $0.role == .assistant }
        guard let last = reply.last else { return .cutOff }
        if reply.contains(where: { $0.terminalStopReason == "cancelled" }) {
            return .ended(ChatReplyEnd(outcome: .stopped))
        }
        return last.completedAt != nil ? .ended(ChatReplyEnd(outcome: .done)) : .cutOff
    }

    // MARK: - Accepting

    struct Submission: Sendable {
        var chat: UUID
        var client: UUID
        var number: Int64
        var digest: String
        var text: String
        var model: String?
        var reasoning: String?
        var attachments = 0
        var pictures = 0
        var attachmentBytes = 0
        var external: Bool
    }

    enum Admission {
        /// Nothing with that id: the caller finishes with `accept` or `abandon`.
        case new
        case known(ChatMessageRecord)
        case refused(ChatMessagesAPI.Refusal)
    }

    /// Whether the message can be taken. A resend waits for the request it
    /// repeats, so the two never both add it.
    func admit(_ submission: Submission) async -> Admission {
        await loaded()
        let key = Key(chat: submission.chat, client: submission.client)
        while accepting[key] != nil {
            await withCheckedContinuation { accepting[key]?.append($0) }
        }
        // Held from here on, so nothing can slip in while the chat is read.
        accepting[key] = []
        var admission = Admission.new
        let chat = await ChatMessagesAPI.chat(submission.chat)
        if chat == nil {
            admission = .refused(.chatNotFound)
        } else if let known = chats[submission.chat]?.first(where: { $0.clientId == submission.client }) {
            admission =
                known.digest != submission.digest
                ? .refused(.idConflict) : known.status == .deleted ? .refused(.deleted) : .known(known)
        } else if let chat, let refusal = await ChatMessagesAPI.refusal(for: submission, in: chat) {
            admission = .refused(refusal)
        } else {
            let waiting = chats[submission.chat]?.filter { $0.status == .queued }.count ?? 0
            let arriving = accepting.keys.filter { $0.chat == submission.chat }.count
            if waiting + arriving > Self.maxQueued { admission = .refused(.queueFull) }
        }
        if case .new = admission { return .new }
        release(key)
        return admission
    }

    private func release(_ key: Key) {
        for waiter in accepting.removeValue(forKey: key) ?? [] { waiter.resume() }
    }

    /// Gives up on a message `admit` let in (its attachments were refused).
    func abandon(_ submission: Submission) {
        release(Key(chat: submission.chat, client: submission.client))
    }

    /// Saves the message, then offers it to its chat. Returns once it is on
    /// disk and an open, free chat has taken it.
    func accept(
        _ submission: Submission,
        attachments files: [Attachment],
        encoded: Data?
    ) async -> Result<ChatMessageRecord, ChatMessagesAPI.Refusal> {
        let chat = submission.chat
        defer { abandon(submission) }
        let id = ChatMessageRecord.messageId(chatId: chat, clientId: submission.client)
        let size = encoded?.count ?? 0
        // Counted until the record itself holds the size.
        defer { if encoded != nil { acceptingBytes -= size } }
        if let encoded {
            acceptingBytes += size
            guard attachmentBytes + acceptingBytes <= Self.maxAttachmentBytes else {
                return .failure(.attachmentStorageFull)
            }
            do { try await store.saveAttachments(encoded, message: id) } catch { return .failure(.storageFailed) }
        }
        // It may have been deleted while the attachments were read.
        guard await ChatMessagesAPI.chat(chat) != nil else {
            store.removeAttachments(message: id)
            return .failure(.chatNotFound)
        }
        let record = ChatMessageRecord(
            clientId: submission.client,
            id: id,
            sequence: submission.number,
            digest: submission.digest,
            text: submission.text,
            model: submission.model,
            reasoning: submission.reasoning,
            attachmentCount: submission.attachments,
            pictureCount: submission.pictures,
            attachmentBytes: submission.attachmentBytes,
            fileBytes: size,
            external: submission.external,
            createdAt: now()
        )
        var records = chats[chat] ?? []
        records.insert(record, at: records.firstIndex { $0.sequence > record.sequence } ?? records.endIndex)
        chats[chat] = records
        unsaved.insert(id)
        do {
            try await store.save(records, chat: chat)
        } catch {
            unsaved.remove(id)
            chats[chat]?.removeAll { $0.id == id }
            store.removeAttachments(message: id)
            save(chat)
            return .failure(.storageFailed)
        }
        unsaved.remove(id)
        guard chats[chat]?.contains(where: { $0.id == id }) == true else { return .failure(.chatNotFound) }
        if !files.isEmpty, attachments.count < 4 { attachments[id] = files }
        arrivals.finish(submission.number, chat: chat)
        drain(chat)
        publish(id, in: chat)
        scheduleRetry()
        let accepted = chats[chat]?.first { $0.id == id } ?? record
        Self.log.info("accepted \(id, privacy: .public) for \(chat, privacy: .public)")
        return .success(accepted)
    }

    private var attachmentBytes: Int { chats.values.joined().reduce(0) { $0 + $1.fileBytes } }

    /// A request ended without adding a message: one behind it may go.
    func arrivalEnded(chat: UUID) {
        drain(chat)
    }

    // MARK: - Reading and taking back

    /// The chat's messages, in order.
    func messages(in chat: UUID) async -> [ChatMessageRecord] {
        await loaded()
        prune(chat)
        return chats[chat] ?? []
    }

    /// `messages(in:)` as they are now, for the event stream.
    func currentMessages(in chat: UUID) -> [ChatMessageRecord] { chats[chat] ?? [] }

    enum Removal { case deleted, started, unknown }

    /// Takes a message back unless its turn is in the chat. Repeatable.
    func delete(client: UUID, in chat: UUID) async -> Removal {
        await loaded()
        guard let record = chats[chat]?.first(where: { $0.clientId == client }) else { return .unknown }
        switch record.status {
        case .deleted: return .deleted
        case .running, .done, .failed: return .started
        case .queued: break
        }
        // Being compared with the transcript, where its turn may already be.
        guard !unchecked.contains(chat) else {
            await checked(chat)
            return await delete(client: client, in: chat)
        }
        if let offer = offers[chat], offer.messages.contains(record.id) {
            guard !offer.ticket.isClaimed else { return .started }
            // The run being prepared for it finds the ticket answered and
            // ends; what went with it is offered again.
            offer.ticket.withdraw()
        }
        update(record.id, in: chat) { record in
            record.status = .deleted
            record.finishedAt = now()
            Self.dropPayload(&record)
        }
        dropFile(of: record)
        // A crash must not bring it back.
        try? await store.save(chats[chat] ?? [], chat: chat)
        drain(chat)
        return .deleted
    }

    private func checked(_ chat: UUID) async {
        check(chat)
        while unchecked.contains(chat) { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// The chat is gone: so are its messages and their files.
    func chatDeleted(_ chat: UUID) {
        ChatEventWatcher.shared.chatDeleted(chat)
        unchecked.remove(chat)
        guard let records = chats.removeValue(forKey: chat) else { return }
        offers.removeValue(forKey: chat)?.ticket.withdraw()
        for record in records { dropFile(of: record) }
        store.saveSoon([], chat: chat)
    }

    // MARK: - Sending

    /// A message waits for the chat: relay messages and host results let it
    /// go first.
    func goesFirst(in chat: UUID) -> Bool {
        chats[chat]?.contains { $0.status == .queued } ?? false
    }

    /// Something a chat waited on ended: every waiting message is offered again.
    func retry() {
        guard isLoaded else { return }
        for (chat, records) in chats {
            if unchecked.contains(chat) {
                check(chat)
            } else if records.contains(where: { !$0.status.isFinal || $0.text != nil }) {
                sweep(chat)
                drain(chat)
            }
        }
        scheduleRetry()
    }

    /// Offers the chat everything that waits, as one turn, when it looks
    /// free. Never inside the caller's task: a run would inherit what is
    /// bound there.
    private func drain(_ chat: UUID) {
        guard isLoaded, !unchecked.contains(chat), offers[chat] == nil else { return }
        let ready = waiting(in: chat).prefix {
            !unsaved.contains($0.id) && !arrivals.hasEarlier(than: $0.sequence, chat: chat)
        }
        guard !ready.isEmpty else { return }
        for record in ready {
            guard let reason = permanentRefusal(of: record, in: chat) else { continue }
            fail([record.id], in: chat, reason: reason)
            return drain(chat)
        }
        guard Self.blocker(of: chat) == nil else { return }
        let batch = ChatMessageBatch.next(of: Array(ready))
        guard batch.allSatisfy({ $0.fileBytes == 0 || attachments[$0.id] != nil }) else {
            return readAttachments(of: batch, in: chat)
        }
        guard let first = batch.first else { return }
        let ids = batch.map(\.id)
        let ticket = HostTurnTicket(turnId: first.id)
        ticket.owner = OwnerTurn(
            messageIds: ids,
            attachments: ids.flatMap { attachments[$0] ?? [] },
            model: first.model,
            reasoning: first.reasoning,
            external: batch.contains(where: \.external)
        )
        offers[chat] = Offer(messages: ids, ticket: ticket)
        HostTurnDelivery.offer(ticket, text: ChatMessageBatch.text(of: batch), to: chat) { [weak self] outcome in
            self?.answered(ticket, in: chat, outcome: outcome)
        }
    }

    private func waiting(in chat: UUID) -> [ChatMessageRecord] {
        (chats[chat] ?? []).filter { $0.status == .queued }
    }

    private func readAttachments(of batch: [ChatMessageRecord], in chat: UUID) {
        guard reading.insert(chat).inserted else { return }
        Task { @MainActor in
            var complete = true
            for record in batch where record.fileBytes > 0 && attachments[record.id] == nil {
                if let files = await store.loadAttachments(message: record.id) {
                    attachments[record.id] = files
                } else {
                    complete = false
                }
            }
            reading.remove(chat)
            // A file that can't be read now may be later (a locked key).
            if complete { drain(chat) } else { scheduleRetry() }
        }
    }

    private func answered(_ ticket: HostTurnTicket, in chat: UUID, outcome: HostTurnOutcome) {
        guard let offer = offers[chat], offer.ticket === ticket, let turnId = ticket.turnId else { return }
        offers[chat] = nil
        switch outcome {
        case .accepted:
            started(offer.messages, as: turnId, in: chat)
            confirm(turnId, in: chat)
            sweep(chat)
        case .gone:
            chatDeleted(chat)
        case .busy:
            if let turns = ticket.alreadySentIn {
                adopt(offer.messages, in: chat, from: turns)
                drain(chat)
            } else if let reason = ticket.rejection {
                fail(offer.messages, in: chat, reason: reason)
                drain(chat)
            } else if ticket.isWithdrawn {
                // One was deleted: the others are still to be offered.
                HostTurnDelivery.nudge()
            }
        }
        scheduleRetry()
    }

    /// Resends that outlived their records: those of `ids` whose turn is
    /// already in `turns` are not sent again. The others stay queued.
    private func adopt(_ ids: [UUID], in chat: UUID, from turns: [ChatTurnData]) {
        for id in ids where turns.contains(where: { $0.holds(phoneMessage: id) }) {
            guard let record = chats[chat]?.first(where: { $0.id == id }) else { continue }
            settle(id, in: chat, from: turns)
            dropFile(of: record)
        }
        save(chat)
    }

    /// Why the message can never be sent into the chat as it is now.
    private func permanentRefusal(of record: ChatMessageRecord, in chat: UUID) -> ChatMessageRecord.Reason? {
        guard let session = ChatSessionsManager.shared.session(for: chat) else { return nil }
        return ChatMessagesAPI.permanentRefusal(
            text: record.attachmentCount == 0 ? record.text ?? "" : "",
            choosesModel: record.model != nil || record.reasoning != nil,
            in: session
        )
    }

    // MARK: - Progress

    private func started(_ ids: [UUID], as turnId: UUID, in chat: UUID) {
        for id in ids where status(of: id, in: chat) == .queued {
            update(id, in: chat) { record in
                record.status = .running
                record.turnId = turnId
                record.startedAt = now()
            }
            attachments[id] = nil
        }
        save(chat)
        Self.log.info("started \(ids.count) as \(turnId, privacy: .public) in \(chat, privacy: .public)")
    }

    private func status(of id: UUID, in chat: UUID) -> ChatMessageRecord.Status? {
        chats[chat]?.first { $0.id == id }?.status
    }

    private func fail(_ ids: [UUID], in chat: UUID, reason: ChatMessageRecord.Reason) {
        for record in chats[chat] ?? [] where ids.contains(record.id) && !record.status.isFinal {
            update(record.id, in: chat) { record in
                record.status = .failed
                record.reason = reason
                record.finishedAt = now()
                Self.dropPayload(&record)
            }
            dropFile(of: record)
            Self.log.notice("\(record.id, privacy: .public) can't be sent: \(reason.rawValue, privacy: .public)")
        }
        save(chat)
    }

    /// The reply to the user turn `turnId` ended in `chat`. May come before
    /// the delivery itself reports that the turn was taken.
    func replyEnded(turnId: UUID, in chat: UUID, _ end: ChatReplyEnd) {
        let offered = offers[chat].flatMap { $0.ticket.turnId == turnId ? $0.messages : nil } ?? []
        finish(turnId, offered: offered, in: chat) { record in
            record.status = end.status
            record.reason = end.reason
            record.detail = end.detail
        }
    }

    private func finish(
        _ turnId: UUID,
        offered: [UUID] = [],
        in chat: UUID,
        _ change: (inout ChatMessageRecord) -> Void
    ) {
        let ended = (chats[chat] ?? []).filter {
            !$0.status.isFinal && ($0.turnId == turnId || offered.contains($0.id))
        }
        guard !ended.isEmpty else { return }
        for record in ended {
            update(record.id, in: chat) { record in
                change(&record)
                record.turnId = turnId
                record.startedAt = record.startedAt ?? now()
                record.finishedAt = now()
            }
            attachments[record.id] = nil
        }
        save(chat)
        confirm(turnId, in: chat)
    }

    /// Ends messages whose reply is over though nobody said so (a stop
    /// before the run began, a chat object that went away).
    private func sweep(_ chat: UUID) {
        guard offers[chat] == nil else { return }
        let records = chats[chat] ?? []
        let running = Set(records.filter { $0.status == .running }.compactMap(\.turnId))
        if !running.isEmpty, ChatReplies.current(in: chat) == nil {
            if let live = ChatReplies.sessions(of: chat).first {
                settleEnded(running, in: chat, from: live.turns.map { ChatTurnData(from: $0) })
            } else {
                Task { @MainActor in
                    guard case .found(let session) = await HostTurnDelivery.stored(chat),
                        ChatReplies.current(in: chat) == nil
                    else { return }
                    settleEnded(running, in: chat, from: session.turns)
                }
            }
        }
        for turnId in Set(records.filter { $0.status != .queued && $0.text != nil }.compactMap(\.turnId)) {
            confirm(turnId, in: chat)
        }
    }

    private func settleEnded(_ turnIds: Set<UUID>, in chat: UUID, from turns: [ChatTurnData]) {
        for turnId in turnIds {
            switch Self.replyEnd(of: turnId, in: turns) {
            case .ended(let end): replyEnded(turnId: turnId, in: chat, end)
            case .cutOff:
                finish(turnId, in: chat) { record in
                    record.status = .failed
                    record.reason = .interrupted
                }
            case nil: break
            }
        }
    }

    /// Drops the text and files of the turn's messages once it is in the
    /// stored transcript, where a crash can't lose it.
    private func confirm(_ turnId: UUID, in chat: UUID) {
        guard confirming.insert(turnId).inserted else { return }
        Task { @MainActor in
            let saved = await HostTurnDelivery.isSaved(turnId: turnId, in: chat)
            confirming.remove(turnId)
            let records = (chats[chat] ?? []).filter { $0.turnId == turnId && $0.text != nil }
            guard let first = records.first else { return }
            // Still not found: tools may have run by now.
            let since = first.startedAt.map { now().timeIntervalSince($0) } ?? 0
            guard saved || (since >= Self.actsAfter && !first.mayHaveActed) else { return scheduleRetry() }
            for record in records {
                update(record.id, in: chat) { record in
                    if saved { Self.dropPayload(&record) } else { record.mayHaveActed = true }
                }
                if saved { dropFile(of: record) }
            }
            save(chat)
            scheduleRetry()
        }
    }

    private static func dropPayload(_ record: inout ChatMessageRecord) {
        record.confirmed = true
        record.text = nil
        record.fileBytes = 0
    }

    private func dropFile(of record: ChatMessageRecord) {
        attachments[record.id] = nil
        if record.fileBytes > 0 { store.removeAttachments(message: record.id) }
    }

    private func dropUnownedFiles(in chat: UUID) {
        for record in chats[chat] ?? [] where record.attachmentCount > 0 && record.fileBytes == 0 {
            store.removeAttachments(message: record.id)
        }
    }

    // MARK: - Why the chat can't take a message now

    enum Wait: String, Sendable {
        case busy, behind, starting, question, compacting, loading
        case localModel = "local_model"
    }

    /// Nil when nothing seen here stops the chat from taking a turn.
    static func blocker(of chat: UUID) -> Wait? {
        let sessions = ChatReplies.sessions(of: chat)
        if sessions.contains(where: \.isHydratingTranscript) { return .loading }
        if sessions.contains(where: \.compactionState.isRunning) { return .compacting }
        if ChatReplies.current(in: chat) != nil {
            let asks =
                sessions.contains { $0.promptQueue.current != nil }
                || SessionActivityMonitor.shared.status(for: chat) == .waitingForInput
            return asks ? .question : .busy
        }
        return sessions.contains(where: \.refusesLocalBusySend) ? .localModel : nil
    }

    /// Where a queued message stands: its place in line and what it waits for.
    func place(of record: ChatMessageRecord, in chat: UUID) -> (position: Int, reason: Wait)? {
        guard record.status == .queued else { return nil }
        let queued = waiting(in: chat)
        let position = (queued.firstIndex { $0.id == record.id } ?? 0) + 1
        let next = offers[chat]?.messages ?? ChatMessageBatch.next(of: queued).map(\.id)
        guard next.contains(record.id) else { return (position, .behind) }
        return (position, Self.blocker(of: chat) ?? (HostTurnDelivery.openSession(chat) == nil ? .starting : .busy))
    }

    // MARK: - Bookkeeping

    private func update(
        _ id: UUID,
        in chat: UUID,
        _ change: (inout ChatMessageRecord) -> Void
    ) {
        guard let index = chats[chat]?.firstIndex(where: { $0.id == id }), var record = chats[chat]?[index] else {
            return
        }
        let before = record.status
        change(&record)
        chats[chat]?[index] = record
        if record.status != before { publish(id, in: chat) }
    }

    private func publish(_ id: UUID, in chat: UUID) {
        guard let record = chats[chat]?.first(where: { $0.id == id }) else { return }
        ChatEventWatcher.shared.publish(record, in: chat)
    }

    private func save(_ chat: UUID) {
        store.saveSoon(chats[chat] ?? [], chat: chat)
    }

    /// Forgets finished messages past their age or count.
    private func prune(_ chat: UUID) {
        guard var records = chats[chat] else { return }
        let count = records.count
        let oldest = now().addingTimeInterval(-Self.retention)
        records.removeAll { $0.status.isFinal && $0.text == nil && ($0.finishedAt ?? $0.createdAt) < oldest }
        var extra = records.filter { $0.status.isFinal && $0.text == nil }.count - Self.maxFinished
        records.removeAll { record in
            guard extra > 0, record.status.isFinal, record.text == nil else { return false }
            extra -= 1
            return true
        }
        guard records.count != count else { return }
        chats[chat] = records.isEmpty ? nil : records
        save(chat)
    }

    /// Runs `retry` again while anything is unfinished.
    private func scheduleRetry() {
        let open = chats.values.joined().filter { !$0.status.isFinal || $0.text != nil }
        guard !open.isEmpty else {
            retryTask?.cancel()
            retryTask = nil
            retryFires = .distantFuture
            return
        }
        let unconfirmed = open.contains { $0.status != .queued && $0.text != nil && !$0.mayHaveActed }
        let fires = Date().addingTimeInterval(unconfirmed ? Self.confirmInterval : Self.retryInterval)
        guard retryTask == nil || fires < retryFires else { return }
        retryTask?.cancel()
        retryFires = fires
        let wait = Duration.seconds(max(0, fires.timeIntervalSinceNow))
        retryTask = Task.detached {
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await ChatMessageQueue.shared.retryDue()
        }
    }

    private func retryDue() {
        retryTask = nil
        for chat in Array(chats.keys) { prune(chat) }
        retry()
    }

    #if DEBUG
        /// Forgets everything in memory and reads the disk again, as a
        /// relaunch does, or starts empty.
        func _reloadForTesting(empty: Bool = false) async {
            retryTask?.cancel()
            retryTask = nil
            await loading?.value
            for offer in offers.values { offer.ticket.withdraw() }
            (chats, offers, attachments) = ([:], [:], [:])
            (unchecked, checking, unsaved, reading, confirming) = ([], [], [], [], [])
            isLoaded = false
            loading = nil
            now = { Date() }
            store.flushSync(timeout: 5)
            if empty {
                isLoaded = true
                loading = Task {}
            } else {
                start()
                await loading?.value
            }
        }
    #endif
}

extension ChatMessageRecord.Reason {
    /// The refusals that don't pass by themselves.
    init?(permanent refusal: DispatchSessionContinuation.Refusal) {
        switch refusal {
        case .localCommand: self = .localCommand
        case .hostedElsewhere: self = .hostedElsewhere
        default: return nil
        }
    }
}
