// Copyright © 2026 osaurus.

import Foundation
import os

/// Each agent's trust level, kept in `config/agent-trust.json` apart from the
/// agent files, so no agent document, import, sync or config apply can set
/// one. Only the picker on the agent's page calls `setLevel`.
///
/// Whatever is missing or unreadable fails closed: Restricted when the agent
/// is the caller, Full when it is the target.
final class AgentTrustStore: @unchecked Sendable {
    static let shared = AgentTrustStore()

    private static let log = Logger(subsystem: "ai.osaurus", category: "agent.trust")
    static let maxChanges = 500

    private let lock = NSLock()
    private let overrideDirectory: URL?
    /// The loaded record and the file it came from. `record` nil: unreadable.
    private var loaded: (url: URL, record: AgentTrustRecord?)?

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
            return record.levels[agentId] ?? (Self.isShipped(agentId) ? .full : .restricted)
        }
    }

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
        mutate { $0.levels[agentId] = Self.isShipped(agentId) ? $0.levels[agentId] : nil }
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
            guard let record = current() else { return AgentTurnTrust(level: .restricted) }
            return record.chats[chatId]
        }
    }

    func loweredChats() -> [UUID: AgentTurnTrust] {
        lock.withLock { current()?.chats ?? [:] }
    }

    /// Another agent started a turn in `chatId`. The level only goes down
    /// until a person types there: what a lower agent wrote stays in the
    /// transcript and could act through any later turn.
    func noteTurn(inChat chatId: UUID, startedWith trust: AgentTurnTrust) {
        let before = turnTrust(ofChat: chatId)
        let level = min(before?.level ?? .full, trust.level)
        let after = level == .full && !trust.isLimited ? nil : AgentTurnTrust(level: level, isLimited: trust.isLimited)
        guard before != after else { return }
        mutate { $0.chats[chatId] = after }
    }

    /// A person's own message starts a turn in `chatId`.
    func notePersonTurn(inChat chatId: UUID) {
        guard turnTrust(ofChat: chatId) != nil else { return }
        mutate { $0.chats[chatId] = nil }
    }

    /// Puts back what a turn that never began replaced.
    func restore(_ trust: AgentTurnTrust?, ofChat chatId: UUID) {
        guard turnTrust(ofChat: chatId) != trust else { return }
        mutate { $0.chats[chatId] = trust }
    }

    // MARK: - Automations

    /// The level behind an automation: nil when only the owner made it.
    func level(ofAutomation id: UUID) -> AgentTrustLevel? {
        lock.withLock {
            guard let record = current() else { return .restricted }
            return record.automations[id]
        }
    }

    func noteAutomation(_ id: UUID, changedBy level: AgentTrustLevel) {
        guard level < (self.level(ofAutomation: id) ?? .full) else { return }
        mutate { $0.automations[id] = level }
    }

    func forgetAutomation(_ id: UUID) {
        guard level(ofAutomation: id) != nil else { return }
        mutate { $0.automations[id] = nil }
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
        }
        loaded = (url, record)
        return record
    }

    /// `startingOver`: an unreadable file is replaced, which only the owner's
    /// own choice of a level may do.
    @discardableResult
    private func mutate(startingOver: Bool = false, _ change: (inout AgentTrustRecord) -> Void) -> Bool {
        lock.withLock {
            guard var record = current() ?? (startingOver ? AgentTrustRecord() : nil) else { return false }
            let before = record
            change(&record)
            guard record != before || startingOver else { return true }
            return save(record)
        }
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
