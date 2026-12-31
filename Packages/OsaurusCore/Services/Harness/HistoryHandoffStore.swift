//
//  HistoryHandoffStore.swift
//  osaurus
//
//  Which turns of a chat each harness session has seen, one file per chat in
//  `~/.osaurus/config/harness-history/`. A chat that moves between harnesses
//  gets only the turns its next one missed (docs/HARNESS_RUNTIMES.md,
//  "Moving a chat to another model or account").
//

import Foundation

/// Where a harness's conversation really lives. Claude Code runtimes with one
/// config directory share their sessions; a Pi runtime has its own.
struct HistoryOwner: Hashable, Sendable {
    let key: String
    /// The conversation ends with the process, so nothing about it is kept.
    let endsWithProcess: Bool

    init(_ runtime: HarnessRuntime) {
        switch runtime.kind {
        case .claudeCode:
            let directory = ClaudeCodeSessionLocator.configDirectory(environment: runtime.environment)
            key = "claude:" + directory.standardizedFileURL.resolvingSymlinksInPath().path
        case .piRPC:
            key = "pi:" + runtime.id.uuidString.lowercased()
        }
        endsWithProcess = !runtime.resumesSessions
    }
}

/// What is known of the session a message is about to go to.
enum HistorySessionState: Sendable {
    /// Its file (or, for one that ends with its process, the process) exists.
    case present
    /// It doesn't, or not where Osaurus can see it.
    case absent
    /// This harness doesn't tell.
    case unknown
}

@MainActor
final class HistoryHandoffStore: ObservableObject {
    static let shared = HistoryHandoffStore()

    struct Seen: Codable, Equatable {
        /// Turn id to `HistoryTurn.fingerprint`.
        var turns: [String: String]
        /// The harness session these turns are in.
        var sessionId: String
        /// Its file was there once, so a missing one means it is gone.
        var hadFile = false
    }

    struct Choice: Codable, Equatable {
        var owner: String
        var mode: HistoryHandoffMode
    }

    struct Record: Codable, Equatable {
        var owners: [String: Seen] = [:]
        /// Replies that hold only an error Osaurus wrote.
        var skipped: Set<UUID> = []
        /// Messages an owner was sent and never took (stopped, or failed),
        /// by owner. The person saw that, so it is not told of them later;
        /// another owner is.
        var untaken: [String: Set<UUID>] = [:]
        /// What the person picked for the pending switch.
        var choice: Choice?
        /// Set when the chat's file was unreadable: the date from which its
        /// record can be trusted, instead of `trackingSince`.
        var since: Date?
    }

    /// A message on its way: what its owner has seen once it is taken.
    struct Delivery {
        let id = UUID()
        let owner: HistoryOwner
        let sessionId: String
        /// The person's turn that went out.
        let message: UUID
        let turns: [String: String]
        /// False for a message that left the handoff for the next one.
        let settlesChoice: Bool
    }

    /// Goes up with every change, for views.
    @Published private(set) var revision = 0

    private struct Tracking: Codable { var since: Date }
    private var directory: URL?
    private var records: [UUID: Record] = [:]
    private var since: Date?
    /// Sessions that end with their process. Never written to disk.
    private var processOwners: [UUID: [String: Seen]] = [:]
    private var unsettled: [UUID: (delivery: Delivery, session: HarnessSession)] = [:]
    /// The runs under way in each chat, oldest first. A stopped one can
    /// still be starting its process when the next begins.
    private var runs: [UUID: [(id: UUID, owner: String)]] = [:]

    // MARK: - Reading

    /// When this Mac began keeping records. Which harness saw an older turn
    /// was never written down.
    @discardableResult
    func trackingSince() -> Date {
        let url = folder().appendingPathComponent("tracking.json")
        if let since { return since }
        if let data = try? Data(contentsOf: url), let stored = try? JSONDecoder().decode(Tracking.self, from: data) {
            since = stored.since
            return stored.since
        }
        let now = Date()
        since = now
        write(Tracking(since: now), to: url)
        return now
    }

    func record(_ chatId: UUID) -> Record {
        let url = fileURL(chatId)
        if let record = records[chatId] { return record }
        var record = Record()
        if let data = try? Data(contentsOf: url) {
            if let stored = try? JSONDecoder().decode(Record.self, from: data) {
                record = stored
            } else {
                // Taken for a chat from before records were kept, so nothing
                // is sent twice.
                print("[Osaurus] Failed to decode harness-history/\(url.lastPathComponent)")
                record.since = Date()
            }
        }
        records[chatId] = record
        return record
    }

    /// The turns the owner's session has not seen. `window`: when it ran,
    /// needed only while nothing is recorded for it.
    func unseen(
        _ turns: [HistoryTurn],
        chatId: UUID,
        owner: HistoryOwner,
        sessionId: String,
        state: HistorySessionState,
        window: ClaudeCodeSessionWindow? = nil
    ) -> [HistoryTurn] {
        let untaken = record(chatId).untaken[owner.key] ?? []
        let turns = turns.filter { !untaken.contains($0.id) }
        if let seen = seen(chatId, owner), seen.sessionId == sessionId {
            if state == .absent, seen.hadFile || owner.endsWithProcess { return turns }
            return turns.filter { seen.turns[$0.id.uuidString] != $0.fingerprint }
        }
        if state == .absent || owner.endsWithProcess { return turns }
        // The session is there, or may be, and nothing says what is in it.
        // Any turn from before records were kept, and from when the session
        // ran, counts as seen: carrying it could repeat the whole chat to a
        // session that has it.
        let held = Set((window?.held(turns) ?? turns[...]).map(\.id))
        return turns.filter { !held.contains($0.id) || !predatesTracking($0, chatId: chatId) }
    }

    func predatesTracking(_ turn: HistoryTurn, chatId: UUID) -> Bool {
        guard let date = turn.date else { return true }
        return date < (record(chatId).since ?? trackingSince())
    }

    func hasSeen(_ chatId: UUID, owner: HistoryOwner, sessionId: String) -> Bool {
        seen(chatId, owner)?.sessionId == sessionId
    }

    func mode(_ chatId: UUID, owner: HistoryOwner) -> HistoryHandoffMode {
        guard let choice = record(chatId).choice, choice.owner == owner.key else { return .configured }
        return choice.mode
    }

    /// True for a message the owner was sent, never took, and has not had
    /// with a later one.
    func neverTook(_ turnId: UUID, chatId: UUID, owner: HistoryOwner) -> Bool {
        record(chatId).untaken[owner.key]?.contains(turnId) == true
            && seen(chatId, owner)?.turns[turnId.uuidString] == nil
    }

    /// Osaurus's own loop among the owners. It reads the whole chat each
    /// time, so only what `wasTaken` asks about is noted for it.
    private static let ownLoop = "osaurus"

    /// Osaurus's own loop answered with the chat's message `turnId` in front of it.
    func noteAnswered(_ turnId: UUID, chatId: UUID) {
        update(chatId) { record in
            record.owners[Self.ownLoop, default: Seen(turns: [:], sessionId: "")].turns[turnId.uuidString] = ""
        }
    }

    /// Whether any harness, or Osaurus's own loop, has the chat's message
    /// `turnId`. False when nothing readable says so.
    func wasTaken(_ turnId: UUID, chatId: UUID) -> Bool {
        let id = turnId.uuidString
        return record(chatId).owners.values.contains { $0.turns[id] != nil }
            || processOwners[chatId]?.values.contains { $0.turns[id] != nil } == true
    }

    func isReplying(_ chatId: UUID, owner: HistoryOwner) -> Bool { runs[chatId]?.last?.owner == owner.key }

    private func seen(_ chatId: UUID, _ owner: HistoryOwner) -> Seen? {
        let kept = record(chatId)
        return owner.endsWithProcess ? processOwners[chatId]?[owner.key] : kept.owners[owner.key]
    }

    // MARK: - A message's way

    func runBegan(_ id: UUID, chatId: UUID, owner: HistoryOwner) {
        runs[chatId, default: []].append((id, owner.key))
        revision += 1
    }

    /// `untaken`: the message this run sent, when nothing said the harness
    /// took it. A stopped one may turn out to be, once the harness settles.
    func runEnded(_ id: UUID, chatId: UUID, owner: HistoryOwner, untaken message: UUID?) {
        guard let index = runs[chatId]?.firstIndex(where: { $0.id == id }) else { return }
        runs[chatId]?.remove(at: index)
        revision += 1
        guard let message else { return }
        if unsettled[chatId] == nil {
            leave(message, chatId: chatId, owner: owner)
        } else {
            Task { await settle(chatId) }
        }
    }

    /// Waits until what became of every earlier message is known. The
    /// harness takes the next one only after that anyway.
    func waitForEarlier(than id: UUID, chatId: UUID) async {
        while let first = runs[chatId]?.first, first.id != id, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
        await settle(chatId)
    }

    /// The message was written to the harness. Nothing counts as seen yet.
    func sent(_ delivery: Delivery, chatId: UUID, session: HarnessSession) {
        unsettled[chatId] = (delivery, session)
    }

    /// The harness has the message, and the handoff with it.
    func taken(_ chatId: UUID) {
        guard let delivery = unsettled.removeValue(forKey: chatId)?.delivery else { return }
        let previous = seen(chatId, delivery.owner)
        let seen = Seen(
            turns: delivery.turns,
            sessionId: delivery.sessionId,
            hadFile: previous?.sessionId == delivery.sessionId && previous?.hadFile == true
        )
        update(chatId) { record in
            if delivery.owner.endsWithProcess {
                processOwners[chatId, default: [:]][delivery.owner.key] = seen
            } else {
                record.owners[delivery.owner.key] = seen
            }
            record.untaken[delivery.owner.key]?.remove(delivery.message)
            if delivery.settlesChoice { record.choice = nil }
        }
    }

    /// It never got there: the handoff goes with the next message.
    func notTaken(_ chatId: UUID) { unsettled[chatId] = nil }

    /// Waits until it is known whether a stopped message was taken.
    func settle(_ chatId: UUID) async {
        guard let open = unsettled[chatId] else { return }
        let wasTaken = await open.session.messageWasTaken()
        guard unsettled[chatId]?.delivery.id == open.delivery.id else { return }
        if wasTaken {
            taken(chatId)
        } else {
            notTaken(chatId)
            leave(open.delivery.message, chatId: chatId, owner: open.delivery.owner)
        }
    }

    private func leave(_ message: UUID, chatId: UUID, owner: HistoryOwner) {
        update(chatId) { $0.untaken[owner.key, default: []].insert(message) }
    }

    /// A reply the harness wrote in a turn it started itself.
    func noteOwnReply(_ turnId: UUID, chatId: UUID, owner: HistoryOwner) {
        guard seen(chatId, owner) != nil else { return }
        update(chatId) { record in
            record.owners[owner.key]?.turns[turnId.uuidString] = ""
            processOwners[chatId]?[owner.key]?.turns[turnId.uuidString] = ""
        }
    }

    func noteFile(_ chatId: UUID, owner: HistoryOwner) {
        guard record(chatId).owners[owner.key]?.hadFile == false else { return }
        update(chatId) { $0.owners[owner.key]?.hadFile = true }
    }

    func skip(_ turnId: UUID, chatId: UUID) { update(chatId) { $0.skipped.insert(turnId) } }

    func choose(_ mode: HistoryHandoffMode, chatId: UUID, owner: HistoryOwner) {
        update(chatId) { $0.choice = Choice(owner: owner.key, mode: mode) }
    }

    /// Drops deleted chats' records.
    func forget(chatIds: [UUID]) {
        for id in chatIds {
            let url = fileURL(id)
            records[id] = nil
            processOwners[id] = nil
            unsettled[id] = nil
            runs[id] = nil
            try? FileManager.default.removeItem(at: url)
        }
        revision += 1
    }

    /// As after a relaunch.
    func reloadForTesting() {
        directory = nil
        _ = folder()
    }

    // MARK: - Disk

    private func update(_ chatId: UUID, _ change: (inout Record) -> Void) {
        let before = record(chatId)
        var record = before
        change(&record)
        records[chatId] = record
        revision += 1
        if record != before { write(record, to: fileURL(chatId)) }
    }

    private func folder() -> URL {
        let current = OsaurusPaths.config().appendingPathComponent("harness-history", isDirectory: true)
        if current != directory {
            // Another root (tests): nothing in memory belongs to it.
            directory = current
            records = [:]
            since = nil
            processOwners = [:]
            unsettled = [:]
            runs = [:]
        }
        return current
    }

    private func fileURL(_ chatId: UUID) -> URL {
        folder().appendingPathComponent(chatId.uuidString.lowercased() + ".json")
    }

    private func write(_ value: some Encodable, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: folder(), withIntermediateDirectories: true)
            try JSONEncoder().encode(value).write(to: url, options: .atomic)
        } catch {
            print("[Osaurus] Failed to save harness-history/\(url.lastPathComponent): \(error)")
        }
    }
}
