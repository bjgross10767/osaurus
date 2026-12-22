//
//  HarnessToolSurface.swift
//  osaurus
//
//  The Osaurus tools an agent's harness process gets over the MCP bridge:
//  the same per-agent gates the built-in loop applies, less what only
//  Osaurus's own loop can run or show.
//

import Foundation

@MainActor
enum HarnessToolSurface {
    /// Tools a harness turn can call but never show: their result becomes a
    /// chat card only when Osaurus's own loop post-processes it.
    nonisolated static let chatRenderedToolNames: Set<String> = [
        "share_artifact", "image", "video", "render_chart",
    ]

    /// Run a sub-loop on the agent's built-in model, which a harness agent
    /// does not have.
    nonisolated static let handoffToolNames: Set<String> = [
        ConfiguratorHandoffTool.toolName, ArchitectHandoffTool.toolName,
    ]

    /// Every name a harness token for `agentId` may call. Empty when the
    /// agent's tools are off.
    static func names(agentId: UUID, allowsConfigWrites: Bool) -> Set<String> {
        let manager = AgentManager.shared
        let capabilities = manager.effectiveCapabilities(for: agentId)
        guard capabilities.toolsEnabled else { return [] }
        let resolved = SystemPromptComposer.resolveTools(agentId: agentId, executionMode: .none)
            .map(\.function.name)
        var names = Set(resolved)
        // Manual tool mode keeps the loop's lifecycle tools to the ticked
        // names; `clarify` follows its own switch. Whether a person can
        // answer is checked on each call (`HarnessClarifyBridge`).
        if capabilities.clarifyEnabled { names.insert(HarnessClarifyBridge.toolName) }
        names.formUnion(ToolRegistry.shared.toolGrantSnapshot(agentId: agentId).enabledDynamicNames)
        names.formUnion(ClaudeCodeConfiguration.osaurusReadOnlyTools)
        if allowsConfigWrites { names.insert(HarnessGrantStore.configWriteToolName) }
        // Listed only with its switch on and a model of its own set.
        if HarnessComputerUse.availabilityRefusal(agentId: agentId) != nil {
            names.remove(HarnessComputerUse.toolName)
        }
        // The chat relay tools are on the external deny list but bound to the
        // harness token's own chat, so `filtered` would drop them. They stay
        // when the agent has them (the global setting, or its own pick).
        let relay = names.intersection(ChatRelayPolicy.toolNames)
        return filtered(names).union(relay)
    }

    /// What no harness token may list, whatever the agent's settings say.
    nonisolated static func filtered(_ names: Set<String>) -> Set<String> {
        names
            .subtracting(HarnessGrantStore.deniedToolNames)
            .subtracting(HarnessGrantStore.refusedLoopToolNames)
            .subtracting(ToolRegistry.externallyDeniedToolNames)
            .subtracting(ToolRegistry.capabilityToolNames)
            .subtracting(handoffToolNames)
            .subtracting(chatRenderedToolNames)
    }
}
