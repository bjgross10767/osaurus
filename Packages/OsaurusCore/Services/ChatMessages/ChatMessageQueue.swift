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
//  sent. A message's text is dropped only once that turn is on the drive
//  (`ChatTranscriptFlush`). One the
//  chat failed to take a few times, or whose reply may have used tools, is
//  not sent again by itself: it ends as failed and keeps its text until the
//  owner sends it again or takes it back.
//

import Foundation
import os

@MainActor
final class ChatMessageQueue: ObservableObject {
    static let shared = ChatMessageQueue()

    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "chat.messages")

    // MARK: - Limits

    /// Messages one chat may have waiting, with those that never reached it.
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
    /// Tries the chat may begin and lose before a message fails: as many as
    /// a relay message gets, each after a longer rest.
    nonisolated static let maxAttempts = ChatRelayEngine.maxFailedAttempts
    /// How often a message's attachments are tried to be read before it fails.
    static let maxAttachmentTries = 3
    /// How long a reply runs before it counts as one that may have used tools.
    static let actsAfter: TimeInterval = 2

    // MARK: - State

    private let store = ChatMessageStore.shared
    private let arrivals = ChatMessageArrivals.shared
    private var chats: [UUID: [ChatMessageRecord]] = [:] { didSet { objectWillChange.send() } }
    private var loading: Task<Void, Never>?
    private var isLoaded = false
    /// Chats whose saved messages can't be read. Their files are left alone
    /// and tried again; nothing is taken in.
    private var unreadable: [UUID: ChatMessageStore.Unreadable] = [:] { didSet { objectWillChange.send() } }
    /// When a chat's messages were last set aside: those before are not
    /// known here any more, which is not the same as deleted.
    private(set) var setAsideAt: [UUID: Date] = [:]
    /// macOS doesn't let the app read the key of the queue's files: no chat
    /// takes messages from the phone.
    private(set) var isKeyBlocked = false { didSet { objectWillChange.send() } }
    /// Chats the person deleted before their messages were read.
    private var erased: Set<UUID> = []
    private var reloading: Task<Void, Never>?
    /// Chats read from disk whose messages haven't been compared with the
    /// stored transcript yet. Nothing is sent to them before.
    private var unchecked: Set<UUID> = []
    private var checking: Set<UUID> = []
    /// Accepted messages whose save hasn't returned.
    private var unsaved: Set<UUID> = []
    /// The turn each chat is being offered now.
    private var offers: [UUID: Offer] = [:]
    /// Offers waiting for their mark to be on disk.
    private var handing: [UUID: Task<Void, Never>] = [:]
    /// Chats the owner wrote to while they were being offered a turn: should
    /// that fail, they don't rest.
    private var askedAgain: Set<UUID> = []
    private var readingKeys = false
    /// Attachments read back for the next message of a chat.
    private var attachments: [UUID: [Attachment]] = [:]
    /// Chats whose attachments are being read back.
    private var reading: Set<UUID> = []
    /// Failed tries to read a message's attachments.
    private var attachmentTries: [UUID: Int] = [:]
    /// Messages being taken back, until that is on disk.
    private var deleting: Set<UUID> = []
    /// Changed messages to announce, while several change together.
    private var changed: [UUID]?
    /// The app is quitting: nothing is sent any more.
    private(set) var isQuitting = false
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
    /// Leaves them alone while the queue is switched off.
    func start() {
        guard loading == nil, ChatMessagesAPI.isAvailable else { return }
        loading = Task { @MainActor in
            let saved = await store.load()
            setAsideAt = saved.setAside.filter { !erased.contains($0.key) }
            take(in: saved)
            isLoaded = true
            retry()
        }
    }

    private func take(in saved: ChatMessageStore.Saved) {
        let read = saved.chats.filter { !erased.contains($0.key) }
        arrivals.skip(past: read.values.joined().map(\.sequence).max() ?? 0)
        for (chat, records) in read {
            chats[chat] = records.sorted { $0.sequence < $1.sequence }
            if records.contains(where: \.isOpen) { unchecked.insert(chat) }
            prune(chat)
        }
        let left = saved.unreadable.filter { !erased.contains($0.key) }
        for (chat, why) in left where unreadable[chat] == nil {
            Self.log.error("messages of \(chat, privacy: .public) can't be read: \("\(why)", privacy: .public)")
        }
        if unreadable != left { unreadable = left }
    }

    /// Tries again to read what couldn't be read.
    private func reload() async {
        guard !unreadable.isEmpty else { return }
        if reloading == nil {
            reloading = Task { @MainActor in
                let asked = Set(unreadable.keys)
                var saved = await store.load(only: asked)
                // Without a chat deleted, or set aside, meanwhile.
                saved.chats = saved.chats.filter { unreadable[$0.key] != nil }
                saved.unreadable = saved.unreadable.filter { unreadable[$0.key] != nil }
                take(in: saved)
                reloading = nil
                for (chat, records) in saved.chats {
                    // Failed ones too, whose text is nowhere else.
                    let news = records.filter { !$0.status.isFinal || $0.isUndelivered }
                    ChatEventWatcher.shared.publish(news, in: chat)
                }
                if !saved.chats.isEmpty { retry() }
            }
        }
        await reloading?.value
    }

    /// Whether the chat's saved messages are known, so that they can be shown
    /// and added to.
    func isReadable(_ chat: UUID) async -> Bool {
        await loaded()
        if unreadable[chat] != nil { await reload() }
        return unreadable[chat] == nil
    }

    /// The app is quitting and stops every reply. What isn't in a chat yet
    /// stays in line for the next launch.
    func quit() { isQuitting = true }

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
            case .missing: return await chatIsGone(chat)
            case .found(let session):
                let onHarness = Self.isOnHarness(session)
                together(in: chat) {
                    for record in chats[chat] ?? [] where record.isOpen {
                        settle(record.id, in: chat, from: session.turns, onHarness: onHarness)
                    }
                }
            }
            unchecked.remove(chat)
            save(chat)
            dropUnownedFiles(in: chat)
            sweep(chat)
            drain(chat)
            scheduleRetry()
        }
    }

    /// Whether the chat runs on Claude Code or Pi: a process of its own that
    /// finishes what it was given without the app.
    /// Yes for one that can't be looked up: then nothing is sent twice.
    private static func isOnHarness(_ chat: ChatSessionData?) -> Bool {
        guard let chat else { return true }
        return AgentManager.shared.effectiveHarness(for: chat.agentId ?? Agent.defaultId) != nil
    }

    /// The chat was not found. Nothing is erased for that: the store may only
    /// just have opened, or come up empty. When it says so once more, open
    /// and with its list read, the messages end as failed and keep their
    /// text. Only a chat the person deletes takes them along (`chatDeleted`).
    private func chatIsGone(_ chat: UUID) async {
        guard await HostTurnDelivery.isGone(chat) else { return scheduleRetry() }
        offers.removeValue(forKey: chat)?.ticket.withdraw()
        unchecked.remove(chat)
        let open = (chats[chat] ?? []).filter(\.isOpen)
        guard !open.isEmpty else { return }
        together(in: chat) {
            for record in open {
                update(record.id, in: chat) { record in
                    let isLost = record.text != nil
                    if !record.status.isFinal || isLost {
                        record.status = .failed
                        record.reason = isLost ? .chatNotFound : .interrupted
                    }
                    if isLost { record.turnId = nil }
                    record.handedOver = nil
                    record.finishedAt = record.finishedAt ?? now()
                }
                attachments[record.id] = nil
            }
        }
        save(chat)
        Self.log.notice("\(chat, privacy: .public) is gone; \(open.count) messages kept as failed")
    }

    /// Brings a message in line with the transcript `turns`, when no reply to
    /// it runs. Its text stays until `confirm` has seen the turn on the drive.
    private func settle(_ id: UUID, in chat: UUID, from turns: [ChatTurnData], onHarness: Bool = false) {
        let turn = turns.first { $0.holds(phoneMessage: id) }
        update(id, in: chat) { record in
            guard let turn else {
                return self.settleWithoutTurn(&record, onHarness: onHarness)
            }
            guard !record.status.isFinal else { return }
            record.turnId = turn.id
            record.startedAt = record.startedAt ?? record.createdAt
            switch Self.replyEnd(of: turn.id, in: turns) {
            case .ended(let reply):
                record.status = reply.status
                record.reason = reply.reason
            case .cutOff, nil:
                record.status = .failed
                record.reason = .interrupted
            }
            record.finishedAt = now()
        }
    }

    /// `settle` for a message whose turn the transcript doesn't have.
    private func settleWithoutTurn(_ record: inout ChatMessageRecord, onHarness: Bool) {
        guard record.text != nil else {
            // It was there and was removed since.
            guard !record.status.isFinal else { return }
            record.status = .failed
            record.reason = .interrupted
            record.finishedAt = now()
            return
        }
        let wasTried = record.status == .running || record.handedOver != nil
        // Claude Code may have it, and nothing on disk says so for certain.
        let mayBeTaken = !record.status.isFinal && wasTried && (onHarness || record.handedToHarness == true)
        guard record.status.isFinal || record.mayHaveActed || mayBeTaken else {
            // Nothing came of it: it goes again, unless the app ended each
            // time it was sent.
            if wasTried { record.attempts = (record.attempts ?? 0) + 1 }
            record.handedOver = nil
            let isSpent = record.attempts ?? 0 >= Self.maxAttempts
            record.status = isSpent ? .failed : .queued
            record.reason = isSpent ? .notDelivered : nil
            record.finishedAt = isSpent ? now() : nil
            record.turnId = nil
            record.startedAt = nil
            return
        }
        // Its reply ran and may have used tools, so only the owner can send
        // it again. The text is nowhere else.
        if record.status != .failed {
            record.status = .failed
            record.reason = .interrupted
        }
        if mayBeTaken { record.detail = "Osaurus quit while sending it. It may have run." }
        record.turnId = nil
        record.handedOver = nil
        record.finishedAt = record.finishedAt ?? now()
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
        var key: ChatMessageKey?
    }

    enum Admission {
        /// Nothing with that id, or only a try that never reached the chat:
        /// the caller finishes with `accept` or `abandon`.
        case new
        case known(ChatMessageRecord)
        case refused(ChatMessagesAPI.Refusal)
    }

    /// Whether the message can be taken. A resend waits for the request it
    /// repeats, so the two never both add it.
    func admit(_ submission: Submission) async -> Admission {
        guard await isReadable(submission.chat) else { return .refused(.unreadable) }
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
        } else if let known = chats[submission.chat]?.first(where: { $0.clientId == submission.client }),
            known.digest != submission.digest || !known.isUndelivered
        {
            admission =
                known.digest != submission.digest
                ? .refused(.idConflict) : known.status == .deleted ? .refused(.deleted) : .known(known)
        } else if let chat, let refusal = await ChatMessagesAPI.refusal(for: submission, in: chat) {
            admission = .refused(refusal)
        } else {
            // New, or one that failed on the way and is sent again.
            let waiting =
                (chats[submission.chat] ?? []).filter {
                    ($0.status == .queued || $0.isUndelivered) && $0.clientId != submission.client
                }
                .count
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
    /// disk and an open, free chat has taken it. A failed one with the same
    /// id is replaced, and comes back when the save fails.
    func accept(
        _ submission: Submission,
        attachments files: [Attachment],
        encoded: Data?
    ) async -> Result<ChatMessageRecord, ChatMessagesAPI.Refusal> {
        let chat = submission.chat
        defer { abandon(submission) }
        let id = ChatMessageRecord.messageId(chatId: chat, clientId: submission.client)
        let size = encoded?.count ?? 0
        let replaced = chats[chat]?.first { $0.id == id }
        // Counted until the record itself holds the size.
        defer { if encoded != nil { acceptingBytes -= size } }
        if let encoded {
            acceptingBytes += size
            guard attachmentBytes - (replaced?.fileBytes ?? 0) + acceptingBytes <= Self.maxAttachmentBytes else {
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
            key: submission.key,
            createdAt: replaced?.createdAt ?? now()
        )
        chats[chat]?.removeAll { $0.id == id }
        insert(record, in: chat)
        unsaved.insert(id)
        do {
            try await store.save(chats[chat] ?? [], chat: chat)
        } catch {
            unsaved.remove(id)
            // Not when the chat was deleted meanwhile.
            if chats[chat]?.contains(where: { $0.id == id }) == true {
                chats[chat]?.removeAll { $0.id == id }
                if let replaced { insert(replaced, in: chat) } else { store.removeAttachments(message: id) }
                save(chat)
            }
            await checkKey()
            return .failure(.storageFailed)
        }
        unsaved.remove(id)
        guard chats[chat]?.contains(where: { $0.id == id }) == true else { return .failure(.chatNotFound) }
        if !files.isEmpty, attachments.count < 4 { attachments[id] = files }
        arrivals.finish(submission.number, chat: chat)
        // The owner is here: a chat that rests after a failed try is asked now.
        HostTurnDelivery.clearRest(chat)
        if offers[chat] != nil { askedAgain.insert(chat) }
        drain(chat)
        await handing[chat]?.value
        publish([id], in: chat)
        scheduleRetry()
        let accepted = chats[chat]?.first { $0.id == id } ?? record
        Self.log.info("accepted \(id, privacy: .public) for \(chat, privacy: .public)")
        return .success(accepted)
    }

    private func insert(_ record: ChatMessageRecord, in chat: UUID) {
        var records = chats[chat] ?? []
        records.insert(record, at: records.firstIndex { $0.sequence > record.sequence } ?? records.endIndex)
        chats[chat] = records
    }

    private var attachmentBytes: Int { chats.values.joined().reduce(0) { $0 + $1.fileBytes } }

    /// A request ended without adding a message: one behind it may go.
    func arrivalEnded(chat: UUID) async {
        drain(chat)
        await handing[chat]?.value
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

    enum Removal { case deleted, started, unknown, unreadable, failed }

    /// Takes a message back unless its turn is in the chat. Repeatable.
    func delete(client: UUID, in chat: UUID) async -> Removal {
        guard await isReadable(chat) else { return .unreadable }
        guard let record = chats[chat]?.first(where: { $0.clientId == client }) else { return .unknown }
        while deleting.contains(record.id) { try? await Task.sleep(for: .milliseconds(20)) }
        guard let record = chats[chat]?.first(where: { $0.clientId == client }) else { return .unknown }
        switch record.status {
        case .deleted: return .deleted
        case .failed where record.isUndelivered: break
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
        // Out of the line at once, but only announced when a crash can't
        // bring it back.
        deleting.insert(record.id)
        defer { deleting.remove(record.id) }
        var taken = record
        taken.status = .deleted
        taken.finishedAt = now()
        Self.dropPayload(&taken)
        replace(taken, in: chat)
        do {
            try await store.save(chats[chat] ?? [], chat: chat)
        } catch {
            replace(record, in: chat)
            save(chat)
            drain(chat)
            scheduleRetry()
            return .failed
        }
        dropFile(of: record)
        publish([record.id], in: chat)
        drain(chat)
        return .deleted
    }

    private func replace(_ record: ChatMessageRecord, in chat: UUID) {
        guard let index = chats[chat]?.firstIndex(where: { $0.id == record.id }) else { return }
        chats[chat]?[index] = record
    }

    private func checked(_ chat: UUID) async {
        check(chat)
        while unchecked.contains(chat) { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// The person deleted the chat: so go its messages and their files.
    func chatDeleted(_ chat: UUID) {
        ChatEventWatcher.shared.chatDeleted(chat)
        guard ChatMessagesAPI.isAvailable else { return }
        if !isLoaded { erased.insert(chat) }
        unchecked.remove(chat)
        unreadable[chat] = nil
        setAsideAt[chat] = nil
        store.forgetSetAside(chat: chat)
        offers.removeValue(forKey: chat)?.ticket.withdraw()
        for record in chats.removeValue(forKey: chat) ?? [] { dropFile(of: record) }
        store.saveSoon([], chat: chat)
    }

    // MARK: - Shown on the Mac

    /// Messages the chat doesn't have: those that wait, and those that failed
    /// on the way.
    func outside(of chat: UUID) -> [ChatMessageRecord] {
        (chats[chat] ?? []).filter { $0.status == .queued || $0.isUndelivered }
    }

    /// Whether messages for the chat wait here, or may: not read yet, or not
    /// readable now. Deleting the chat would delete them.
    func mayHoldMessages(for chat: UUID) -> Bool {
        guard ChatMessagesAPI.isAvailable else { return false }
        return !isLoaded || unreadable[chat] != nil || !outside(of: chat).isEmpty
    }

    func unreadable(in chat: UUID) -> ChatMessageStore.Unreadable? { unreadable[chat] }

    /// Every chat whose messages can't be read, also those not on this Mac.
    var unreadableChats: [UUID] { unreadable.keys.sorted { $0.uuidString < $1.uuidString } }

    /// Looks whether macOS lets the app read the key of the queue's files.
    func checkKey() async {
        let isBlocked = await Task.detached(priority: .utility) { ChatMessageSeal.isKeyBlocked }.value
        if isBlocked != isKeyBlocked { isKeyBlocked = isBlocked }
    }

    /// By the person's choice: moves the chat's unreadable messages out of
    /// the way, so that the phone can send to it again. The file is kept.
    func setUnreadableAside(in chat: UUID) async {
        guard unreadable[chat] != nil, let time = await store.setAside(chat: chat) else { return }
        // Deleted meanwhile.
        guard unreadable[chat] != nil else { return store.forgetSetAside(chat: chat) }
        setAsideAt[chat] = time
        unreadable[chat] = nil
        ChatEventWatcher.shared.queueSetAside(chat)
        Self.log.notice("unreadable messages of \(chat, privacy: .public) set aside")
    }

    // MARK: - Sending

    /// A message waits for the chat: relay messages and host results let it
    /// go first.
    func goesFirst(in chat: UUID) -> Bool {
        chats[chat]?.contains { $0.status == .queued } ?? false
    }

    /// Something a chat waited on ended: every waiting message is offered again.
    func retry() {
        guard isLoaded, !isQuitting else { return }
        if !unreadable.isEmpty { Task { @MainActor in await reload() } }
        for (chat, records) in chats {
            if unchecked.contains(chat) {
                check(chat)
            } else if records.contains(where: \.isOpen) {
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
        guard isLoaded, !isQuitting, !unchecked.contains(chat), offers[chat] == nil else { return }
        let ready = waiting(in: chat).prefix {
            !unsaved.contains($0.id) && !arrivals.hasEarlier(than: $0.sequence, chat: chat)
        }
        guard !ready.isEmpty else { return }
        for record in ready {
            if record.key?.state == .unknown { return readKeys() }
            guard let reason = record.key?.refusal ?? permanentRefusal(of: record, in: chat) else { continue }
            fail([record.id], in: chat, reason: reason)
            return drain(chat)
        }
        let batch = ChatMessageBatch.next(of: Array(ready))
        guard Self.blocker(of: chat, model: batch.first?.model) == nil else { return }
        guard batch.allSatisfy({ $0.fileBytes == 0 || attachments[$0.id] != nil }) else {
            return readAttachments(of: batch, in: chat)
        }
        // While it rests it would only refuse.
        guard let first = batch.first, !HostTurnDelivery.mustRest(chat) else { return }
        let ids = batch.map(\.id)
        let ticket = HostTurnTicket(turnId: first.id)
        ticket.owner = OwnerTurn(
            messageIds: ids,
            attachments: ids.flatMap { attachments[$0] ?? [] },
            model: first.model,
            reasoning: first.reasoning,
            external: batch.contains(where: \.external),
            keys: batch.compactMap(\.key)
        )
        offers[chat] = Offer(messages: ids, ticket: ticket)
        // On disk first: if the app ends during the try, the next launch
        // knows there was one.
        let onHarness = Self.isOnHarness(ChatSessionsManager.shared.session(for: chat))
        for id in ids {
            update(id, in: chat) { record in
                record.handedOver = now()
                record.handedToHarness = onHarness
            }
        }
        let text = ChatMessageBatch.text(of: batch)
        handing[chat] = Task.detached { await self.handOver(ticket, text: text, to: chat) }
    }

    /// Offers the turn `drain` made, once the mark is saved.
    private func handOver(_ ticket: HostTurnTicket, text: String, to chat: UUID) async {
        let isMarked = (try? await store.save(chats[chat] ?? [], chat: chat)) != nil
        guard offers[chat]?.ticket === ticket else { return }
        handing[chat] = nil
        guard isMarked, !isQuitting, !ticket.isWithdrawn else {
            return answered(ticket, in: chat, outcome: .busy)
        }
        HostTurnDelivery.offer(ticket, text: text, to: chat) { [weak self] outcome in
            self?.answered(ticket, in: chat, outcome: outcome)
        }
    }

    /// Reads the Mac's list of keys, off the main actor as the Keychain may
    /// block, and goes on when that worked.
    private func readKeys() {
        guard !readingKeys else { return }
        readingKeys = true
        Task.detached(priority: .utility) {
            APIKeyManager.shared.reload()
            await self.keysRead()
        }
    }

    private func keysRead() {
        readingKeys = false
        let isUnknown = chats.values.joined().contains { $0.status == .queued && $0.key?.state == .unknown }
        if isUnknown { scheduleRetry() } else { retry() }
    }

    /// The try is over and the chat doesn't have the messages.
    private func takeBack(_ ids: [UUID], in chat: UUID) {
        for id in ids where status(of: id, in: chat) == .queued { update(id, in: chat) { $0.handedOver = nil } }
        save(chat)
    }

    private func waiting(in chat: UUID) -> [ChatMessageRecord] {
        (chats[chat] ?? []).filter { $0.status == .queued }
    }

    private func readAttachments(of batch: [ChatMessageRecord], in chat: UUID) {
        guard reading.insert(chat).inserted else { return }
        Task { @MainActor in
            var complete = true
            var lost: [UUID] = []
            for record in batch where record.fileBytes > 0 && attachments[record.id] == nil {
                switch await store.loadAttachments(message: record.id) {
                case .found(let files):
                    attachments[record.id] = files
                    attachmentTries[record.id] = nil
                case .unavailable:
                    complete = false
                case .unreadable:
                    // Its owner may have taken it back meanwhile.
                    guard status(of: record.id, in: chat) == .queued else { continue }
                    let tries = (attachmentTries[record.id] ?? 0) + 1
                    attachmentTries[record.id] = tries
                    if tries < Self.maxAttachmentTries { complete = false } else { lost.append(record.id) }
                }
            }
            reading.remove(chat)
            // Never sent without them: it fails, and the others go.
            if !lost.isEmpty { fail(lost, in: chat, reason: .attachmentUnreadable) }
            if complete { drain(chat) } else { scheduleRetry() }
        }
    }

    private func answered(_ ticket: HostTurnTicket, in chat: UUID, outcome: HostTurnOutcome) {
        guard let offer = offers[chat], offer.ticket === ticket, let turnId = ticket.turnId else { return }
        offers[chat] = nil
        let isAskedAgain = askedAgain.remove(chat) != nil
        switch outcome {
        case .accepted:
            started(offer.messages, as: turnId, in: chat)
            confirm(turnId, in: chat)
            sweep(chat)
        case .gone:
            takeBack(offer.messages, in: chat)
            Task { @MainActor in await chatIsGone(chat) }
        case .failed where isQuitting && !ticket.isClaimed:
            // The quit ended a run that still waited for its slot.
            takeBack(offer.messages, in: chat)
        case .failed:
            lostTry(offer.messages, in: chat)
        case .busy where isQuitting && ticket.isClaimed && ticket.rejection == nil && !ticket.isKeyRefused:
            // The process may have it, and there is no time left to ask. The
            // mark stays for the next launch.
            return
        case .busy:
            takeBack(offer.messages, in: chat)
            if let turns = ticket.alreadySentIn {
                adopt(offer.messages, in: chat, from: turns)
                drain(chat)
            } else if let reason = ticket.rejection {
                fail(offer.messages, in: chat, reason: reason)
                drain(chat)
            } else if ticket.isKeyRefused {
                drain(chat)
            } else if ticket.isWithdrawn {
                // One was deleted: the others are still to be offered.
                HostTurnDelivery.nudge()
            }
        }
        if isAskedAgain, outcome == .failed || outcome == .busy {
            HostTurnDelivery.clearRest(chat)
            drain(chat)
        }
        scheduleRetry()
    }

    /// The chat began the turn and lost it. Its messages stay in line and are
    /// offered again after a rest, until they have had their tries.
    private func lostTry(_ ids: [UUID], in chat: UUID) {
        // Ended by the quit, not by the chat.
        guard !isQuitting else { return }
        var spent: [UUID] = []
        // One the owner stopped has ended already.
        for id in ids where status(of: id, in: chat) == .queued {
            update(id, in: chat) { record in
                record.attempts = (record.attempts ?? 0) + 1
                record.handedOver = nil
                if record.attempts ?? 0 >= Self.maxAttempts { spent.append(id) }
            }
        }
        if spent.isEmpty { save(chat) } else { fail(spent, in: chat, reason: .notDelivered) }
    }

    /// Resends that outlived their records: those of `ids` whose turn is
    /// already in `turns` are not sent again. The others stay queued.
    private func adopt(_ ids: [UUID], in chat: UUID, from turns: [ChatTurnData]) {
        together(in: chat) {
            for id in ids where turns.contains(where: { $0.holds(phoneMessage: id) }) {
                settle(id, in: chat, from: turns)
            }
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
        together(in: chat) {
            for id in ids where status(of: id, in: chat) == .queued {
                update(id, in: chat) { record in
                    record.status = .running
                    record.detail = nil
                    record.turnId = turnId
                    record.startedAt = now()
                }
                attachments[id] = nil
            }
        }
        save(chat)
        Self.log.info("started \(ids.count) as \(turnId, privacy: .public) in \(chat, privacy: .public)")
    }

    private func status(of id: UUID, in chat: UUID) -> ChatMessageRecord.Status? {
        chats[chat]?.first { $0.id == id }?.status
    }

    /// Ends messages that can't be sent. Their text and files stay
    /// (`ChatMessageRecord.isUndelivered`).
    private func fail(_ ids: [UUID], in chat: UUID, reason: ChatMessageRecord.Reason) {
        together(in: chat) {
            for record in chats[chat] ?? [] where ids.contains(record.id) && !record.status.isFinal {
                update(record.id, in: chat) { record in
                    record.status = .failed
                    record.reason = reason
                    // Why the last try was lost, else nothing worth saying.
                    if reason != .notDelivered { record.detail = nil }
                    record.finishedAt = now()
                }
                attachments[record.id] = nil
                Self.log.notice("\(record.id, privacy: .public) can't be sent: \(reason.rawValue, privacy: .public)")
            }
        }
        save(chat)
    }

    /// The reply to the user turn `turnId` ended in `chat`. May come before
    /// the delivery itself reports that the turn was taken.
    func replyEnded(turnId: UUID, in chat: UUID, _ end: ChatReplyEnd) {
        let offered = offers[chat].flatMap { $0.ticket.turnId == turnId ? $0.messages : nil } ?? []
        finish(turnId, offered: offered, in: chat) { record in
            record.status = end.status
            record.reason = isQuitting && end.outcome == .stopped ? .interrupted : end.reason
            record.detail = end.detail
        }
    }

    /// The reply to `turnId` ended and Claude Code never took the message.
    /// Its messages are still in line and are offered again after a rest;
    /// `detail` says why it didn't work.
    func notTaken(turnId: UUID, in chat: UUID, detail: String?) {
        guard let offer = offers[chat], offer.ticket.turnId == turnId else { return }
        for id in offer.messages { update(id, in: chat) { $0.detail = detail } }
        publish(offer.messages, in: chat)
        Self.log.notice("\(turnId, privacy: .public) was not taken; it stays in line")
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
        together(in: chat) {
            for record in ended {
                update(record.id, in: chat) { record in
                    change(&record)
                    record.turnId = turnId
                    record.startedAt = record.startedAt ?? now()
                    record.finishedAt = now()
                }
                attachments[record.id] = nil
            }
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
            case nil:
                // Removed from the chat since, or never saved.
                let left = (chats[chat] ?? []).filter {
                    $0.turnId == turnId && !$0.status.isFinal && ($0.text == nil || $0.mayHaveActed)
                }
                guard !left.isEmpty else { continue }
                together(in: chat) { for record in left { settle(record.id, in: chat, from: turns) } }
                save(chat)
            }
        }
    }

    /// Drops the text and files of the turn's messages once it is in the
    /// stored transcript and that is on the drive, where neither a crash nor
    /// a power cut can lose it.
    private func confirm(_ turnId: UUID, in chat: UUID) {
        guard confirming.insert(turnId).inserted else { return }
        Task { @MainActor in
            var saved = await HostTurnDelivery.isSaved(turnId: turnId, in: chat)
            if saved {
                let files = (chats[chat] ?? []).filter { $0.turnId == turnId && $0.fileBytes > 0 }.map(\.createdAt)
                    .min()
                saved = await ChatTranscriptFlush.flush(filesSince: files)
            }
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
            }
            save(chat)
            if saved { for record in records { dropFile(of: record) } }
            scheduleRetry()
        }
    }

    private static func dropPayload(_ record: inout ChatMessageRecord) {
        record.confirmed = true
        record.handedOver = nil
        record.text = nil
        record.fileBytes = 0
    }

    private func dropFile(of record: ChatMessageRecord) {
        attachments[record.id] = nil
        attachmentTries[record.id] = nil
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

    /// Nil when nothing seen here stops the chat from taking a turn, sent
    /// with `model` when the message names one.
    static func blocker(of chat: UUID, model: String? = nil) -> Wait? {
        let sessions = ChatReplies.sessions(of: chat)
        if sessions.contains(where: \.isHydratingTranscript) { return .loading }
        if sessions.contains(where: \.compactionState.isRunning) { return .compacting }
        if ChatReplies.current(in: chat) != nil {
            let asks =
                sessions.contains { $0.promptQueue.current != nil }
                || SessionActivityMonitor.shared.status(for: chat) == .waitingForInput
            return asks ? .question : .busy
        }
        if sessions.isEmpty {
            // Started now, its run would only be refused.
            return isLocalModelBusy(forClosed: chat, model: model) ? .localModel : nil
        }
        return sessions.contains(where: \.refusesLocalBusySend) ? .localModel : nil
    }

    private static func isLocalModelBusy(forClosed chat: UUID, model: String?) -> Bool {
        guard let stored = ChatSessionsManager.shared.session(for: chat) else { return false }
        return DispatchSessionContinuation.localModelBusy(
            for: stored,
            harness: AgentManager.shared.effectiveHarness(for: stored.agentId ?? Agent.defaultId),
            model: model
        )
    }

    /// The chat has the message and Claude Code hasn't taken it yet: the
    /// reply under way is its own.
    func isBeingTaken(_ id: UUID, in chat: UUID) -> Bool {
        guard let offer = offers[chat] else { return false }
        return offer.ticket.isClaimed && offer.messages.contains(id)
    }

    /// Where a queued message stands: its place in line and what it waits for.
    func place(of record: ChatMessageRecord, in chat: UUID) -> (position: Int, reason: Wait)? {
        guard record.status == .queued else { return nil }
        let queued = waiting(in: chat)
        let position = (queued.firstIndex { $0.id == record.id } ?? 0) + 1
        if let offer = offers[chat] { return (position, offer.messages.contains(record.id) ? .starting : .behind) }
        let next = ChatMessageBatch.next(of: queued)
        guard next.contains(where: { $0.id == record.id }) else { return (position, .behind) }
        if let blocker = Self.blocker(of: chat, model: next.first?.model) { return (position, blocker) }
        let starts = HostTurnDelivery.openSession(chat) == nil || HostTurnDelivery.isResting(chat)
        return (position, starts ? .starting : .busy)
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
        guard record.status != before else { return }
        if changed != nil { changed?.append(id) } else { publish([id], in: chat) }
    }

    /// Announces the changes `body` makes at once.
    private func together(in chat: UUID, _ body: () -> Void) {
        changed = []
        body()
        let ids = changed ?? []
        changed = nil
        publish(ids, in: chat)
    }

    private func publish(_ ids: [UUID], in chat: UUID) {
        let records = (chats[chat] ?? []).filter { ids.contains($0.id) }
        ChatEventWatcher.shared.publish(records, in: chat)
    }

    private func save(_ chat: UUID) {
        store.saveSoon(chats[chat] ?? [], chat: chat)
    }

    /// Forgets finished messages past their age or count.
    private func prune(_ chat: UUID) {
        guard var records = chats[chat] else { return }
        let count = records.count
        let oldest = now().addingTimeInterval(-Self.retention)
        func isPast(_ record: ChatMessageRecord) -> Bool { !record.isOpen && !record.isUndelivered }
        records.removeAll { isPast($0) && ($0.finishedAt ?? $0.createdAt) < oldest }
        var extra = records.filter(isPast).count - Self.maxFinished
        records.removeAll { record in
            guard extra > 0, isPast(record) else { return false }
            extra -= 1
            return true
        }
        guard records.count != count else { return }
        chats[chat] = records.isEmpty ? nil : records
        save(chat)
    }

    /// Runs `retry` again while anything is unfinished.
    private func scheduleRetry() {
        let open = chats.values.joined().filter(\.isOpen)
        guard !open.isEmpty || !unreadable.isEmpty else {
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
            (chats, offers, attachments, handing) = ([:], [:], [:], [:])
            (unchecked, checking, unsaved, reading, confirming, askedAgain) = ([], [], [], [], [], [])
            setAsideAt = [:]
            (unreadable, attachmentTries, erased, isQuitting, isKeyBlocked) = ([:], [:], [], false, false)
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
