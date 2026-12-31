// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Agent trust store")
struct AgentTrustStoreTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("the rule: same or lower is allowed, higher asks, nobody is refused")
    func rule() {
        for caller in AgentTrustLevel.allCases {
            for target in AgentTrustLevel.allCases {
                #expect(
                    AgentStartPolicy.mayStart(caller: caller, target: target)
                        == (target <= caller ? .allowed : .askOwner)
                )
            }
            #expect(AgentStartPolicy.mayStart(caller: nil, target: caller) == .refused)
        }
    }

    @Test("agents that exist at the first launch get Full once; later ones start Restricted")
    func seeding() throws {
        let folder = try directory()
        let old = UUID()
        let new = UUID()
        let store = AgentTrustStore(directory: folder)
        // An unreadable agents folder waits for the next launch.
        store.seedIfNeeded(agentIds: nil)
        store.seedIfNeeded(agentIds: [old])
        #expect(store.level(asCaller: old) == .full)
        #expect(store.level(asCaller: new) == .restricted)

        let relaunched = AgentTrustStore(directory: folder)
        relaunched.seedIfNeeded(agentIds: [old, new])
        #expect(relaunched.level(asCaller: old) == .full)
        #expect(relaunched.level(asCaller: new) == .restricted)

        // Losing the levels is not a first launch.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("agent-trust.json"))
        let lost = AgentTrustStore(directory: folder)
        lost.seedIfNeeded(agentIds: [old])
        #expect(lost.level(asCaller: old) == .restricted)
    }

    @Test("an unreadable file is Restricted for the caller and Full for the target")
    func unreadable() throws {
        let folder = try directory()
        let id = UUID()
        try Data("{".utf8).write(to: folder.appendingPathComponent("agent-trust.json"))
        let store = AgentTrustStore(directory: folder)
        store.seedIfNeeded(agentIds: [id])
        #expect(store.level(asCaller: id) == .restricted)
        #expect(store.level(asTarget: id) == .full)
        #expect(store.level(asCaller: Agent.defaultId) == .restricted)
        #expect(store.turnTrust(ofChat: UUID())?.level == .restricted)
        // Only the owner's own choice starts a new file.
        store.noteAutomation(UUID(), changedBy: .restricted)
        store.forget(id)
        #expect(store.level(asTarget: id) == .full)
        #expect(store.setLevel(.standard, for: id))
        #expect(AgentTrustStore(directory: folder).level(asTarget: id) == .standard)
    }

    @Test("a change is recorded, and a deleted or replaced agent loses its level")
    func changesAndForget() throws {
        let store = AgentTrustStore(directory: try directory())
        let id = UUID()
        store.setLevel(.full, for: id)
        store.setLevel(.full, for: id)
        store.setLevel(.standard, for: id)
        #expect(store.changes(of: id).map(\.from) == [.restricted, .full])
        #expect(store.changes(of: id).map(\.to) == [.full, .standard])
        store.forget(id)
        #expect(store.level(asCaller: id) == .restricted)
    }

    @Test("a chat's level only goes down until a person types in it")
    func turns() throws {
        let folder = try directory()
        let store = AgentTrustStore(directory: folder)
        let chat = UUID()
        store.noteTurn(inChat: chat, startedWith: .full)
        #expect(store.turnTrust(ofChat: chat) == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("agent-trust.json").path))

        store.noteTurn(inChat: chat, startedWith: AgentTurnTrust(level: .restricted, isLimited: true))
        store.noteTurn(inChat: chat, startedWith: .full)
        #expect(
            AgentTrustStore(directory: folder).turnTrust(ofChat: chat)
                == AgentTurnTrust(level: .restricted, isLimited: false)
        )
        store.notePersonTurn(inChat: chat)
        #expect(store.turnTrust(ofChat: chat) == nil)
    }
}
