//
//  HarnessComputerUse.swift
//  osaurus
//
//  When an agent that runs on an external harness may call `computer_use`
//  over the bridge. The run itself is Osaurus's own Computer Use loop, so it
//  needs a model of its own: a harness agent has no chat model for the loop
//  to fall back on.
//

import Foundation

enum HarnessComputerUse {
    static let toolName = ComputerUseTool.toolName

    /// Why a harness agent may not call `computer_use` right now.
    enum Refusal: Equatable, Sendable {
        /// The agent's own Computer Use gate: the per-agent switch, Tools,
        /// or the Default agent. Carries `ComputerUseKind`'s message.
        case notEnabled(String)
        /// Neither the agent's Computer Use model nor Model Defaults names one.
        case noModel(agentName: String)
        /// The harness turn wasn't started by a person in a chat window here.
        case notFromOpenChat

        var message: String {
            switch self {
            case .notEnabled(let message): return message
            case .noModel(let agentName): return HarnessComputerUse.noModelMessage(agentName: agentName)
            case .notFromOpenChat:
                return L(
                    "Computer Use runs only from a chat open on this Mac, never from an automation, a channel, or the API."
                )
            }
        }
    }

    static func noModelMessage(agentName: String) -> String {
        String(
            format: L(
                "%1$@ runs on an external harness, so Computer Use needs a model of its own. Set a Computer Use model for this agent in Agents > %1$@ > Abilities > Subagents > Computer Use > Model, or a default in Models > Model Defaults > Computer Use Model."
            ),
            agentName
        )
    }

    /// The first two steps of Computer Use's model order: the agent's own
    /// Computer Use model, else Model Defaults' Computer Use Model. The third
    /// step (the agent's chat model) never applies to a harness agent.
    static func configuredModel(agentId: UUID, agent: Agent?, config: SubagentConfiguration) -> String? {
        SubagentToolVisibility.effectiveSubagentModel(
            capabilityId: SubagentCapabilityRegistry.computerUse.id,
            isDefault: agentId == Agent.defaultId,
            config: config,
            settings: agent?.settings
        )
    }

    /// Whether the agent may be offered `computer_use` at all: its Computer
    /// Use gate passes and a model is set for it. Nil means it may.
    static func availabilityRefusal(agentId: UUID, agent: Agent?, config: SubagentConfiguration) -> Refusal? {
        if let message = ComputerUseKind.authorizationRefusal(agentId: agentId, agent: agent) {
            return .notEnabled(message)
        }
        guard configuredModel(agentId: agentId, agent: agent, config: config) != nil else {
            return .noModel(agentName: agent?.name ?? L("This agent"))
        }
        return nil
    }

    /// Whether one call may run: everything `availabilityRefusal` checks,
    /// plus a person who started this turn in a chat window on this Mac.
    static func callRefusal(
        agentId: UUID,
        agent: Agent?,
        config: SubagentConfiguration,
        fromOpenChat: Bool
    ) -> Refusal? {
        if let refusal = availabilityRefusal(agentId: agentId, agent: agent, config: config) { return refusal }
        return fromOpenChat ? nil : .notFromOpenChat
    }

    @MainActor
    static func availabilityRefusal(agentId: UUID) -> Refusal? {
        availabilityRefusal(
            agentId: agentId,
            agent: AgentManager.shared.agent(for: agentId),
            config: SubagentConfigurationStore.snapshot()
        )
    }

    @MainActor
    static func callRefusal(grant: HarnessGrant) -> Refusal? {
        callRefusal(
            agentId: grant.agentId,
            agent: AgentManager.shared.agent(for: grant.agentId),
            config: SubagentConfigurationStore.snapshot(),
            fromOpenChat: HarnessBridgeCall.attendedScope(grant: grant, toolName: toolName) != nil
        )
    }
}
