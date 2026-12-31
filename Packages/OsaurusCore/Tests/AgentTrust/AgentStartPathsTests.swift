// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

/// Every way an agent starts another goes through the one rule, and a more
/// trusted agent never starts without the owner's card.
@Suite(.serialized)
@MainActor
struct AgentStartPathsTests {
    private struct Agents {
        let low: UUID
        let full: UUID
    }

    private func withAgents(_ body: (Agents) async throws -> Void) async throws {
        try await ChatHistoryTestStorage.run {
            ToolPermissionPromptService.resetForTesting()
            let low = Agent(name: "Low", autonomousExec: AutonomousExecConfig(enabled: false))
            let full = Agent(name: "Strong", autonomousExec: AutonomousExecConfig(enabled: false))
            AgentManager.shared.add(low)
            AgentManager.shared.add(full)
            #expect(AgentTrustStore.shared.level(asCaller: low.id) == .restricted, "a new agent starts Restricted")
            #expect(AgentTrustStore.shared.setLevel(.full, for: full.id))
            var failure: Error?
            do { try await body(Agents(low: low.id, full: full.id)) } catch { failure = error }
            ToolPermissionPromptService.resetForTesting()
            _ = await AgentManager.shared.delete(id: low.id)
            _ = await AgentManager.shared.delete(id: full.id)
            if let failure { throw failure }
        }
    }

    /// Whether `caller` may start `target`, and the cards shown for it, each
    /// answered with `outcome`.
    private func starts(
        _ caller: AgentStartPolicy.Caller?, _ target: UUID?, answer outcome: ToolPermissionPromptService.PromptOutcome = .denied
    ) async throws -> (allowed: Bool, cards: Int) {
        let caller = try #require(caller)
        var cards = 0
        let presenter: ToolPermissionPromptService.TestPresenter = { id, name, _ in
            #expect(name == "agent_start")
            cards += 1
            Task { @MainActor in ToolPermissionPromptService.resolveForTesting(id: id, outcome: outcome) }
        }
        let allowed = await ToolPermissionPromptService.$presentationOverrideForTests.withValue(presenter) {
            await AgentStartPolicy.permits(caller: caller, target: target, text: "run it")
        }
        return (allowed, cards)
    }

    private func request(_ target: UUID, source: SessionSource, automation: UUID? = nil) -> DispatchRequest {
        var request = DispatchRequest(prompt: "run it", agentId: target, showToast: false, source: source)
        request.subscriptionId = automation
        return request
    }

    @Test("a dispatch by a lower agent starts nothing without the card")
    func dispatch() async throws {
        try await withAgents { agents in
            let request = request(agents.full, source: .chat)
            let caller = ChatExecutionContext.$currentAgentId.withValue(agents.low) {
                AgentStartPolicy.caller(of: request)
            }
            #expect(try await starts(caller, agents.full) == (false, 1))
            #expect(try await starts(caller, agents.full, answer: .allowOnce) == (true, 1))
            // The real door: nobody can answer here, so no task begins.
            let handle = await ChatExecutionContext.$currentAgentId.withValue(agents.low) {
                await BackgroundTaskManager.shared.dispatchChat(request)
            }
            #expect(handle == nil)
            #expect(BackgroundTaskManager.shared.backgroundTasks[request.id] == nil)

            // Same level or lower, and the owner: no card.
            let peer = ChatExecutionContext.$currentAgentId.withValue(agents.full) {
                AgentStartPolicy.caller(of: request)
            }
            #expect(try await starts(peer, agents.full) == (true, 0))
            #expect(try await starts(peer, agents.low) == (true, 0))
            #expect(try await starts(AgentStartPolicy.caller(of: request), agents.full) == (true, 0))
        }
    }

    @Test("an agent in the middle acts at the level of the one behind it")
    func middleAgent() async throws {
        try await withAgents { agents in
            let middle = ChatSession()
            middle.agentId = agents.full
            let chat = UUID()
            middle.sessionId = chat
            LiveChatSessionRegistry.shared.register(middle, id: chat)
            defer { LiveChatSessionRegistry.shared.unregister(id: chat) }
            func caller() -> AgentStartPolicy.Caller {
                ChatExecutionContext.$currentAgentId.withValue(agents.full) {
                    ChatExecutionContext.$currentSessionId.withValue(chat.uuidString) { AgentStartPolicy.currentCaller() }
                }
            }
            #expect(try await starts(caller(), agents.full) == (true, 0))
            AgentTrustStore.shared.noteTurn(inChat: chat, startedWith: AgentTurnTrust(level: .restricted))
            #expect(try await starts(caller(), agents.full) == (false, 1))
            // A plugin's own dispatch names no chat, so it takes the lowest.
            #expect(AgentStartPolicy.trust(ofAgent: agents.full).level == .restricted)
            // An automation or an API message in that chat doesn't lift it.
            AgentTrustStore.shared.noteTurn(inChat: chat, startedWith: .full)
            #expect(AgentTrustStore.shared.turnTrust(ofChat: chat)?.level == .restricted)
            AgentTrustStore.shared.notePersonTurn(inChat: chat)
            #expect(try await starts(caller(), agents.full) == (true, 0))
        }
    }

    @Test("an automation runs at the level of the agents that made or changed it")
    func automation() async throws {
        try await withAgents { agents in
            func make() -> OsaurusEvent {
                OsaurusEvent(
                    name: "probe", isEnabled: false, source: .schedule(.init(frequency: .daily(hour: 3, minute: 0))),
                    target: .agent(id: agents.full, instructions: "run it"))
            }
            let mine = EventManager.shared.create(make())
            let theirs = ChatExecutionContext.$currentAgentId.withValue(agents.low) { EventManager.shared.create(make()) }
            defer {
                EventManager.shared.delete(id: mine.id)
                EventManager.shared.delete(id: theirs.id)
            }
            func caller(_ id: UUID) -> AgentStartPolicy.Caller? {
                // Whoever's task the scheduler runs in says nothing.
                ChatExecutionContext.$currentAgentId.withValue(agents.full) {
                    AgentStartPolicy.caller(of: request(agents.full, source: .automation, automation: id))
                }
            }
            #expect(try await starts(caller(theirs.id), agents.full) == (false, 1))
            #expect(try await starts(caller(mine.id), agents.full) == (true, 0))
            // Changing the owner's automation takes it down, and the owner's
            // own edit of an agent's does not lift it.
            ChatExecutionContext.$currentAgentId.withValue(agents.low) { EventManager.shared.update(mine) }
            EventManager.shared.update(theirs)
            #expect(AgentTrustStore.shared.level(ofAutomation: mine.id) == .restricted)
            #expect(AgentTrustStore.shared.level(ofAutomation: theirs.id) == .restricted)
            EventManager.shared.delete(id: theirs.id)
            #expect(AgentTrustStore.shared.level(ofAutomation: theirs.id) == nil)

            var run = WorkflowCaller(kind: .event)
            run.eventID = mine.id
            #expect(AgentStartPolicy.startTrust(of: run)?.level == .restricted)
        }
    }

    @Test("a workflow's steps never act above the agent that started it, also after a relaunch")
    func workflow() async throws {
        try await withAgents { agents in
            var run = WorkflowCaller(kind: .agent, agentID: agents.full)
            run.startTrust = ChatExecutionContext.$currentAgentId.withValue(agents.low) {
                AgentStartPolicy.startTrust(of: run)
            }
            #expect(run.startTrust?.level == .restricted)
            // A task that lost the agent still has the one on the record.
            #expect(AgentStartPolicy.startTrust(of: WorkflowCaller(kind: .agent, agentID: agents.low))?.level == .restricted)
            #expect(AgentStartPolicy.startTrust(of: WorkflowCaller(kind: .user)) == nil)

            let resumed = try JSONDecoder().decode(WorkflowCaller.self, from: JSONEncoder().encode(run))
            #expect(resumed.startTrust == run.startTrust)
            #expect(AgentStartPolicy.startTrust(of: resumed)?.level == .restricted, "the owner's Resume doesn't lift it")

            let (step, borrows) = ChatExecutionContext.$startTrust.withValue(resumed.startTrust) {
                ChatExecutionContext.$currentAgentId.withValue(agents.full) {
                    (
                        AgentStartPolicy.caller(of: request(agents.full, source: .delegation)),
                        AgentStartPolicy.mayBorrowPermission(of: agents.full)
                    )
                }
            }
            #expect(try await starts(step, agents.full) == (false, 1))
            #expect(!borrows)
            #expect(AgentStartPolicy.mayBorrowPermission(of: agents.full), "the owner's own run")
        }
    }

    @Test("an outside call that names nobody starts nothing, and a key acts as its holder")
    func outside() async throws {
        try await withAgents { agents in
            let unnamed = ChatExecutionContext.$isExternalSurface.withValue(true) { AgentStartPolicy.currentCaller() }
            #expect(unnamed == .unknown)
            #expect(try await starts(unnamed, agents.low) == (false, 0))
            #expect(AgentStartPolicy.trust(ofKeyFor: nil) == .full)
            #expect(AgentStartPolicy.trust(ofKeyFor: "0xnobody").level == .restricted)
            #expect(AgentStartPolicy.caller(of: request(agents.full, source: .http)) == .owner)
        }
    }
}
