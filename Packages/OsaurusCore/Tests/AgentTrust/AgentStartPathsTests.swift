// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

extension OwnerCardSuites {
    /// Every way an agent starts another goes through the one rule. A Restricted
    /// agent never starts a Full one without the owner's card.
    @Suite(.serialized)
    @MainActor
    struct AgentStartPathsTests {
        private struct Agents {
            let low: UUID
            let middle: UUID
            let high: UUID
        }

        /// Three agents at the three levels, in a scratch data folder.
        private func withAgents(_ body: @MainActor (Agents) async throws -> Void) async throws {
            try await ChatHistoryTestStorage.run {
                AgentTrustStore.shared._reloadForTesting()
                ToolPermissionPromptService.resetForTesting()
                var ids: [UUID] = []
                for level in AgentTrustLevel.allCases {
                    let agent = Agent(
                        name: "Trust \(level.rawValue)",
                        autonomousExec: AutonomousExecConfig(enabled: false)
                    )
                    AgentManager.shared.add(agent)
                    #expect(AgentTrustStore.shared.level(asCaller: agent.id) == .restricted, "a new agent starts there")
                    AgentTrustStore.shared.setLevel(level, for: agent.id)
                    ids.append(agent.id)
                }
                defer {
                    ToolPermissionPromptService.resetForTesting()
                    AgentTrustStore.shared._reloadForTesting()
                    Task { for id in ids { _ = await AgentManager.shared.delete(id: id) } }
                }
                try await body(Agents(low: ids[0], middle: ids[1], high: ids[2]))
            }
        }

        /// Runs `start` and answers the card it raises. Returns whether one came
        /// up, and what `start` returned.
        private func answering<T: Sendable>(
            _ outcome: ToolPermissionPromptService.PromptResolution,
            _ start: @escaping @MainActor () async -> T
        ) async -> (asked: Bool, value: T) {
            let presenter: ToolPermissionPromptService.TestPresenter = { _, _, _ in }
            var finished = false
            let task = ToolPermissionPromptService.$presentationOverrideForTests.withValue(presenter) {
                Task { @MainActor in
                    let value = await start()
                    finished = true
                    return value
                }
            }
            var asked = false
            while !finished {
                if let id = ToolPermissionPromptService.presentedPromptIDForTesting {
                    asked = true
                    ToolPermissionPromptService.resolveForTesting(id: id, outcome: outcome)
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return (asked, await task.value)
        }

        private func asAgent<T: Sendable>(_ id: UUID, _ body: @MainActor () async -> T) async -> T {
            await ChatExecutionContext.$currentAgentId.withValue(id) { await body() }
        }

        private func request(to agent: UUID, source: SessionSource = .chat, subscription: UUID? = nil)
            -> DispatchRequest
        {
            DispatchRequest(prompt: "do it", agentId: agent, source: source, subscriptionId: subscription)
        }

        @Test("a dispatch to a higher agent starts nothing unless the owner allows it")
        func delegation() async throws {
            try await withAgents { agents in
                let refused = await answering(.denied) {
                    await self.asAgent(agents.low) {
                        await BackgroundTaskManager.shared.dispatchChat(self.request(to: agents.high))?.id
                    }
                }
                #expect(refused.asked)
                #expect(refused.value == nil)

                for (caller, target) in [
                    (agents.high, agents.high), (agents.high, agents.low), (agents.low, agents.low),
                ] {
                    let free = await answering(.denied) {
                        await self.asAgent(caller) {
                            guard let started = AgentStartPolicy.caller(of: self.request(to: target)) else {
                                return false
                            }
                            return await AgentStartPolicy.permits(caller: started, target: target, text: "do it")
                        }
                    }
                    #expect(!free.asked)
                    #expect(free.value)
                }
            }
        }

        @Test("a middle agent can't pass on what a lower one started")
        func middleAgent() async throws {
            try await withAgents { agents in
                let chat = UUID()
                AgentTrustStore.shared.noteTurn(inChat: chat, startedWith: AgentTurnTrust(level: .restricted))
                let caller = ChatExecutionContext.$currentAgentId.withValue(agents.high) {
                    ChatExecutionContext.$currentSessionId.withValue(chat.uuidString) {
                        AgentStartPolicy.currentCaller()
                    }
                }
                #expect(caller.trust?.level == .restricted)
                let result = await answering(.denied) {
                    await AgentStartPolicy.permits(caller: caller, target: agents.high, text: "do it")
                }
                #expect(result.asked)
                #expect(!result.value)
            }
        }

        @Test("an automation runs at the lowest level that made or changed it")
        func automations() async throws {
            try await withAgents { agents in
                let owners = UUID()
                #expect(AgentStartPolicy.caller(of: request(to: agents.high, subscription: owners)) == .owner)

                let manager = EventManager.shared
                let event = OsaurusEvent(
                    name: "Trust probe",
                    isEnabled: false,
                    source: .schedule(ScheduleSourceConfig(frequency: .daily(hour: 3, minute: 0))),
                    action: .agent(AgentEventAction(target: .local(agents.high), instructions: "do it"))
                )
                _ = await asAgent(agents.low) { manager.create(event).id }
                defer { _ = manager.delete(id: event.id) }
                #expect(AgentTrustStore.shared.level(ofAutomation: event.id) == .restricted)
                #expect(AgentTrustStore.shared.automations(madeBy: agents.low) == [event.id])

                // The owner's agent changing it later does not raise it, and the
                // task it fires from does not count.
                await asAgent(agents.high) { manager.update(event) }
                #expect(AgentTrustStore.shared.automations(madeBy: agents.high) == [event.id])
                let caller = try #require(
                    await asAgent(agents.high) {
                        AgentStartPolicy.caller(of: self.request(to: agents.high, subscription: event.id))
                    }
                )
                #expect(caller.trust?.level == .restricted)
                let fired = await answering(.denied) {
                    await BackgroundTaskManager.shared.dispatchChat(
                        self.request(to: agents.high, source: .automation, subscription: event.id)
                    )?.id
                }
                #expect(fired.asked)
                #expect(fired.value == nil)
            }
        }

        @Test("a workflow's steps act at most as the agent that started it, also after a relaunch")
        func workflows() async throws {
            try await withAgents { agents in
                var caller = WorkflowCaller(kind: .agent, agentID: agents.low)
                caller.startTrust = await asAgent(agents.low) { AgentStartPolicy.startTrust(of: caller) }
                #expect(caller.startTrust?.level == .restricted)
                // The owner runs it again: what it carries stays.
                let saved = try JSONDecoder().decode(WorkflowCaller.self, from: JSONEncoder().encode(caller))
                #expect(AgentStartPolicy.startTrust(of: saved)?.level == .restricted)
                #expect(AgentStartPolicy.startTrust(of: WorkflowCaller(kind: .user)) == nil)

                // A step running as a higher agent still counts as the lower one.
                await ChatExecutionContext.$startTrust.withValue(saved.startTrust) {
                    await asAgent(agents.high) {
                        #expect(AgentStartPolicy.currentCaller().trust?.level == .restricted)
                        #expect(!AgentStartPolicy.mayBorrowPermission(of: agents.middle))
                        #expect(AgentStartPolicy.mayBorrowPermission(of: agents.low))
                    }
                }
            }
        }

        /// A webhook, a feed or a channel starts its workflow outside the app and
        /// with no agent to run as.
        @Test("an event's workflow acts for the owner, or for the lower agent that made the event")
        func eventWorkflow() async throws {
            try await withAgents { agents in
                let made = UUID()
                AgentTrustStore.shared.noteAutomation(made, changedBy: .restricted, agentId: agents.low)
                for (event, mayStart) in [(UUID(), true), (made, false)] {
                    let trust = AgentStartPolicy.startTrust(of: WorkflowCaller(kind: .event, eventID: event))
                    try await ChatExecutionContext.$isExternalSurface.withValue(true) {
                        #expect(AgentStartPolicy.currentCaller() == .unknown)
                        try await ChatExecutionContext.$startTrust.withValue(trust) {
                            #expect(AgentStartPolicy.mayBorrowPermission(of: agents.high) == mayStart)
                            let step = try #require(AgentStartPolicy.caller(of: self.request(to: agents.high)))
                            let result = await self.answering(.denied) {
                                await AgentStartPolicy.permits(caller: step, target: agents.high, text: "do it")
                            }
                            #expect(result.value == mayStart && result.asked == !mayStart)
                        }
                    }
                }
            }
        }

        @Test("an outside caller is its key's agent, and one that names nobody is refused")
        func outsideCallers() async throws {
            try await withAgents { agents in
                #expect(AgentStartPolicy.trust(ofKeyFor: nil) == .full)
                #expect(AgentStartPolicy.trust(ofKeyFor: "0xnobody").level == .restricted)
                let refused = await answering(.allowOnce) {
                    await ChatExecutionContext.$isExternalSurface.withValue(true) {
                        #expect(AgentStartPolicy.currentCaller() == .unknown)
                        return await BackgroundTaskManager.shared.dispatchChat(self.request(to: agents.low))?.id
                    }
                }
                #expect(!refused.asked)
                #expect(refused.value == nil)
            }
        }

        @Test("a plugin and sandbox code act as the lowest of their agent's chats")
        func plugins() async throws {
            try await withAgents { agents in
                #expect(
                    AgentStartPolicy.caller(of: request(to: agents.high, source: .plugin))
                        == .agent(id: agents.high, trust: .full)
                )
                let session = ChatSession()
                let chat = UUID()
                session.sessionId = chat
                session.agentId = agents.high
                LiveChatSessionRegistry.shared.register(session, id: chat)
                defer { LiveChatSessionRegistry.shared.unregister(id: chat) }
                AgentTrustStore.shared.noteTurn(inChat: chat, startedWith: AgentTurnTrust(level: .restricted))
                #expect(
                    AgentStartPolicy.caller(of: request(to: agents.high, source: .plugin))?.trust?.level == .restricted
                )
            }
        }
    }
}
