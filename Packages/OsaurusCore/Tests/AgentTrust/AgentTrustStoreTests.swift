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
        // The unchecked reply is still in the transcript.
        #expect(
            AgentTrustStore(directory: folder).turnTrust(ofChat: chat)
                == AgentTurnTrust(level: .restricted, isLimited: true)
        )
        store.notePersonTurn(inChat: chat)
        #expect(store.turnTrust(ofChat: chat) == nil)
    }

    @Test("after a loss, only what is written down again is trusted", arguments: [true, false])
    func recovered(damaged: Bool) throws {
        let folder = try directory()
        let file = folder.appendingPathComponent("agent-trust.json")
        let old = UUID()
        let chosen = UUID()
        let chat = UUID()
        AgentTrustStore(directory: folder).seedIfNeeded(agentIds: [old, chosen])
        if damaged { try Data("{".utf8).write(to: file) } else { try FileManager.default.removeItem(at: file) }

        let store = AgentTrustStore(directory: folder)
        #expect(store.isUnreadable && store.isLevelLost(of: old))
        #expect(store.setLevel(.full, for: chosen))
        let kept = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter {
            $0.hasPrefix("unreadable-")
        }
        #expect(kept.count == (damaged ? 1 : 0))
        for name in kept { #expect(try Data(contentsOf: folder.appendingPathComponent(name)) == Data("{".utf8)) }

        let new = UUID()
        store.noteNewAgent(new)
        store.noteNewAgent(chosen)
        let made = UUID()
        store.noteAutomation(made, changedBy: nil, isNew: true)
        let newChat = UUID()
        store.noteNewChat(newChat)
        store.noteTurn(inChat: newChat, startedWith: .full)
        store.notePersonTurn(inChat: chat)

        // All of it outlives a relaunch.
        let after = AgentTrustStore(directory: folder)
        after.seedIfNeeded(agentIds: [old, chosen, new])
        #expect(after.isRecovered && !after.isUnreadable)
        #expect(after.level(asCaller: chosen) == .full && after.level(asTarget: chosen) == .full)
        #expect(after.level(asCaller: old) == .restricted && after.level(asTarget: old) == .full)
        #expect(after.isLevelLost(of: old) && !after.isLevelLost(of: new))
        #expect(after.level(asCaller: new) == .restricted && after.level(asTarget: new) == .restricted)
        #expect(after.level(asCaller: Agent.defaultId) == .full)
        #expect(after.level(ofAutomation: made) == nil)
        #expect(after.level(ofAutomation: UUID()) == .restricted)
        #expect(after.turnTrust(ofChat: chat) == nil && after.turnTrust(ofChat: newChat) == nil)
        #expect(after.turnTrust(ofChat: UUID())?.level == .restricted)
        // A replaced agent's id is not unknown, it is new.
        after.forget(chosen)
        #expect(after.level(asTarget: chosen) == .restricted)
        // A chat cleared once can be lowered again.
        after.noteTurn(inChat: chat, startedWith: AgentTurnTrust(level: .standard))
        #expect(after.turnTrust(ofChat: chat)?.level == .standard)
    }

    @Test("every agent that makes or changes an automation is recorded, at any level")
    func makers() throws {
        let folder = try directory()
        let store = AgentTrustStore(directory: folder)
        let full = UUID()
        let low = UUID()
        let automation = UUID()
        store.noteAutomation(automation, changedBy: .full, agentId: full, isNew: true)
        #expect(store.level(ofAutomation: automation) == nil)
        store.noteAutomation(automation, changedBy: .restricted, agentId: low)
        store.noteAutomation(automation, changedBy: nil)
        #expect(store.level(ofAutomation: automation) == .restricted)
        let after = AgentTrustStore(directory: folder)
        #expect(after.automations(madeBy: full) == [automation] && after.automations(madeBy: low) == [automation])
        after.forgetAutomation(automation)
        #expect(after.automations(madeBy: full).isEmpty && after.level(ofAutomation: automation) == nil)
    }

    @Test("a record saved before makers were kept still loads")
    func olderRecord() throws {
        let folder = try directory()
        let id = UUID()
        AgentTrustStore(directory: folder).setLevel(.full, for: id)
        let file = folder.appendingPathComponent("agent-trust.json")
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json["makers"] = nil
        json["isRecovered"] = nil
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        let store = AgentTrustStore(directory: folder)
        #expect(store.level(asCaller: id) == .full && !store.isRecovered)
    }
}
