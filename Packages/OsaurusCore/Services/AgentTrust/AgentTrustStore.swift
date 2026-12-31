// Copyright © 2026 osaurus.

import Foundation
import os

/// Each agent's trust level, kept in `config/agent-trust.json` apart from the
/// agent files, so no agent document, import, sync or config apply can set
/// one. Only the picker on the agent's page calls `setLevel`.
///
/// Whatever is missing or unreadable fails closed: Restricted when the agent
/// is the caller, Full when it is the target. Once the owner sets a level
/// again, that stays so for everything the new record has no entry for
/// (`AgentTrustRecord.isRecovered`), and entries that would mean nothing
/// before, such as a chat being clean, are written down.
final class AgentTrustStore: @unchecked Sendable {
    static let shared = AgentTrustStore()

    private static let log = Logger(subsystem: "ai.osaurus", category: "agent.trust")
    static let maxChanges = 500

    private let lock = NSLock()
    private let overrideDirectory: URL?
    /// The loaded record and the file it came from. `record` nil: unreadable.
    private var loaded: (url: URL, record: AgentTrustRecord?)?
    /// Chats limited while the levels can't be read, so nothing can be saved.
    private var limitedWhileUnreadable: Set<UUID> = []

    init(directory: URL? = nil) { overrideDirectory = directory }

    private var fileURL: URL {
        (overrideDirectory ?? OsaurusPaths.config()).appendingPathComponent("agent-trust.json")
    }

    /// Stands beside the agents rather than the levels: with it present, a
    /// lost levels file is never mistaken for a first launch.
    private var seededMarkerURL: URL {
        (overrideDirectory ?? OsaurusPaths.root()).appendingPathComponent(".agent-trust-seeded")
    }

    // MARK: - Levels

    /// The level `agentId` acts with. Nil (no agent) is Restricted.
    func level(asCaller agentId: UUID?) -> AgentTrustLevel {
        lock.withLock {
            guard let agentId, let record = current() else { return .restricted }
            return record.levels[agentId] ?? (Self.isShipped(agentId) ? .full : .restricted)
        }
    }

    /// The level others need to start `agentId`.
    func level(asTarget agentId: UUID?) -> AgentTrustLevel {
        lock.withLock {
            guard let agentId, let record = current() else { return .full }
            return record.levels[agentId] ?? (Self.isShipped(agentId) || record.isRecovered ? .full : .restricted)
        }
    }

    /// The levels were lost and the owner has not set `agentId`'s again.
    func isLevelLost(of agentId: UUID) -> Bool {
        lock.withLock {
            guard let record = current() else { return true }
            return record.isRecovered && record.levels[agentId] == nil && !Self.isShipped(agentId)
        }
    }

    /// The levels can't be read, and no level was set since.
    var isUnreadable: Bool { lock.withLock { current() == nil } }

    var isRecovered: Bool { lock.withLock { current()?.isRecovered ?? false } }

    /// Agents that come with the app have fixed ids no file can claim.
    private static func isShipped(_ id: UUID) -> Bool {
        id == Agent.defaultId || id == Agent.architectId || Agent.isHiddenBuiltIn(id)
    }

    /// Saves the owner's choice. False when it could not be saved; the level
    /// is then unchanged.
    @discardableResult
    func setLevel(_ level: AgentTrustLevel, for agentId: UUID, now: Date = Date()) -> Bool {
        let from = self.level(asCaller: agentId)
        return mutate(startingOver: true) { record in
            record.levels[agentId] = level
            if from != level {
                record.changes.append(AgentTrustChange(agentId: agentId, from: from, to: level, at: now))
                record.changes = record.changes.suffix(Self.maxChanges)
            }
        }
    }

    /// The agent was deleted, or its file was replaced by an import or a
    /// backup: whatever has its id next starts Restricted.
    func forget(_ agentId: UUID) {
        guard !Self.isShipped(agentId) else { return }
        mutate { $0.levels[agentId] = $0.isRecovered ? .restricted : nil }
    }

    /// A new agent starts Restricted, which a recovered record must say.
    func noteNewAgent(_ agentId: UUID) {
        guard isLevelLost(of: agentId) else { return }
        mutate { $0.levels[agentId] = .restricted }
    }

    /// The first launch with levels: agents that exist now start at Full, so
    /// their chats go on as before. Runs once per data folder. `agentIds` nil:
    /// the agents could not be listed, so this waits for the next launch.
    func seedIfNeeded(agentIds: Set<UUID>?) {
        lock.withLock {
            guard let agentIds, !FileManager.default.fileExists(atPath: seededMarkerURL.path) else { return }
            var record = AgentTrustRecord()
            if FileManager.default.fileExists(atPath: fileURL.path) {
                guard let existing = current() else { return }
                record = existing
            }
            for id in agentIds where record.levels[id] == nil { record.levels[id] = .full }
            guard save(record) else { return }
            FileManager.default.createFile(atPath: seededMarkerURL.path, contents: Data())
            Self.log.notice("gave \(agentIds.count) existing agents the Full trust level")
        }
    }

    func changes(of agentId: UUID) -> [AgentTrustChange] {
        lock.withLock { current()?.changes.filter { $0.agentId == agentId } ?? [] }
    }

    // MARK: - Chats

    /// What lowers `chatId`'s turn below its agent's level, if anything.
    func turnTrust(ofChat chatId: UUID) -> AgentTurnTrust? {
        lock.withLock {
            guard let record = current() else {
                return AgentTurnTrust(level: .restricted, isLimited: limitedWhileUnreadable.contains(chatId))
            }
            let trust = record.chats[chatId] ?? (record.isRecovered ? AgentTurnTrust(level: .restricted) : .full)
            return trust == .full ? nil : trust
        }
    }

    func loweredChats() -> [UUID: AgentTurnTrust] {
        lock.withLock { current()?.chats.filter { $0.value != .full } ?? [:] }
    }

    /// `chatId` is about to get its first message: there is nothing in it yet.
    func noteNewChat(_ chatId: UUID) {
        guard isRecovered else { return }
        mutate { $0.chats[chatId] = $0.chats[chatId] ?? .full }
    }

    /// Another agent started a turn in `chatId`. The level only goes down
    /// until a person types there, and a limit stays as long: what a lower
    /// agent wrote stays in the transcript and could act through any later turn.
    func noteTurn(inChat chatId: UUID, startedWith trust: AgentTurnTrust) {
        let before = turnTrust(ofChat: chatId)
        let after = AgentTurnTrust(
            level: min(before?.level ?? .full, trust.level),
            isLimited: before?.isLimited == true || trust.isLimited
        )
        setTrust(after == .full ? nil : after, ofChat: chatId, insteadOf: before)
    }

    /// The person at this Mac typed in `chatId`.
    func notePersonTurn(inChat chatId: UUID) {
        setTrust(nil, ofChat: chatId, insteadOf: turnTrust(ofChat: chatId))
    }

    /// Puts back what a turn that never began replaced.
    func restore(_ trust: AgentTurnTrust?, ofChat chatId: UUID) {
        setTrust(trust, ofChat: chatId, insteadOf: turnTrust(ofChat: chatId))
    }

    private func setTrust(_ trust: AgentTurnTrust?, ofChat chatId: UUID, insteadOf before: AgentTurnTrust?) {
        guard before != trust else { return }
        lock.withLock {
            guard current() == nil else { return }
            if trust?.isLimited == true {
                limitedWhileUnreadable.insert(chatId)
            } else {
                limitedWhileUnreadable.remove(chatId)
            }
        }
        mutate { $0.chats[chatId] = trust ?? ($0.isRecovered ? .full : nil) }
    }

    // MARK: - Automations

    /// The level behind an automation: nil when only the owner made it.
    func level(ofAutomation id: UUID) -> AgentTrustLevel? {
        lock.withLock {
            guard let record = current() else { return .restricted }
            let level = record.automations[id] ?? (record.isRecovered ? .restricted : .full)
            return level == .full ? nil : level
        }
    }

    /// `level` nil: the owner. `agentId`: the agent that made the change,
    /// kept whatever its level, so the owner can find what it made.
    func noteAutomation(_ id: UUID, changedBy level: AgentTrustLevel?, agentId: UUID? = nil, isNew: Bool = false) {
        let before = isNew ? .full : self.level(ofAutomation: id) ?? .full
        let after = min(before, level ?? .full)
        mutate { record in
            if after < before || (isNew && record.isRecovered) { record.automations[id] = after }
            if let agentId, record.makers[id]?.contains(agentId) != true {
                record.makers[id, default: []].append(agentId)
            }
        }
    }

    func forgetAutomation(_ id: UUID) {
        mutate {
            $0.automations[id] = nil
            $0.makers[id] = nil
        }
    }

    /// The automations `agentId` made or changed, since makers are recorded.
    func automations(madeBy agentId: UUID) -> Set<UUID> {
        lock.withLock { Set(current()?.makers.filter { $0.value.contains(agentId) }.keys.map { $0 } ?? []) }
    }

    // MARK: - Storage

    /// Call with the lock held.
    private func current() -> AgentTrustRecord? {
        let url = fileURL
        if let loaded, loaded.url == url { return loaded.record }
        var record: AgentTrustRecord? = AgentTrustRecord()
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                record = try JSONDecoder().decode(AgentTrustRecord.self, from: Data(contentsOf: url))
            } catch {
                record = nil
                Self.log.error("levels are unreadable: \(String(describing: error), privacy: .public)")
            }
        } else if FileManager.default.fileExists(atPath: seededMarkerURL.path) {
            record = nil
            Self.log.error("the levels file is missing")
        }
        loaded = (url, record)
        return record
    }

    /// `startingOver`: a new record takes the place of a lost one, which only
    /// the owner's own choice of a level may do.
    @discardableResult
    private func mutate(startingOver: Bool = false, _ change: (inout AgentTrustRecord) -> Void) -> Bool {
        lock.withLock {
            guard var record = current() ?? (startingOver ? startOver() : nil) else { return false }
            let before = record
            change(&record)
            guard record != before || startingOver else { return true }
            return save(record)
        }
    }

    /// A record for the levels that were lost; an unreadable file is kept
    /// beside it. Nil when it can't be. Call with the lock held.
    private func startOver() -> AgentTrustRecord? {
        let files = FileManager.default
        // First, so that stopping halfway is not taken for a first launch.
        guard
            files.fileExists(atPath: seededMarkerURL.path)
                || files.createFile(atPath: seededMarkerURL.path, contents: Data())
        else { return nil }
        if files.fileExists(atPath: fileURL.path) {
            let kept = "unreadable-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))-agent-trust.json"
            do {
                try files.moveItem(at: fileURL, to: fileURL.deletingLastPathComponent().appendingPathComponent(kept))
            } catch {
                Self.log.error("could not keep the unreadable levels: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
        let limit = AgentTurnTrust(level: .restricted, isLimited: true)
        return AgentTrustRecord(
            chats: Dictionary(uniqueKeysWithValues: limitedWhileUnreadable.map { ($0, limit) }),
            isRecovered: true
        )
    }

    /// Call with the lock held. A level kept only in memory would come back
    /// higher after a relaunch, so a failed save changes nothing but a turn's.
    private func save(_ record: AgentTrustRecord) -> Bool {
        let url = fileURL
        do {
            OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(record).write(to: url, options: .atomic)
            loaded = (url, record)
            return true
        } catch {
            Self.log.error("save failed: \(String(describing: error), privacy: .public)")
            guard var kept = loaded?.record else { return false }
            kept.chats = record.chats
            kept.automations = record.automations
            loaded = (url, kept)
            return false
        }
    }

    #if DEBUG
        /// Reads the file again, as a relaunch does.
        func _reloadForTesting() { lock.withLock { loaded = nil } }
    #endif
}
