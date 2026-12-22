//
//  HarnessComputerUseTests.swift
//  osaurusTests
//
//  When an agent on an external harness may call `computer_use`: its
//  switch, a Computer Use model of its own, and a chat open on this Mac.
//  Browser Use stays refused.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct HarnessComputerUseTests {
    private let cuId = SubagentCapabilityRegistry.computerUse.id

    private func agent(
        name: String = "Atlas",
        enabled: Bool = true,
        toolsEnabled: Bool = true,
        ownModel: String? = nil
    ) -> Agent {
        var agent = Agent(
            name: name,
            agentAddress: "test-harness-cu-\(UUID().uuidString)",
            toolsEnabled: toolsEnabled
        )
        agent.settings.computerUseEnabled = enabled
        if let ownModel { agent.settings.subagentModelOverrides[cuId] = ownModel }
        return agent
    }

    private func config(globalModel: String? = nil) -> SubagentConfiguration {
        SubagentConfiguration(subagentModelOverrides: globalModel.map { [cuId: $0] } ?? [:])
    }

    // MARK: - Decisions

    @Test func enabledWithAModelIsAllowed() {
        let own = agent(ownModel: "mlx/qwen3-vl-8b")
        #expect(HarnessComputerUse.availabilityRefusal(agentId: own.id, agent: own, config: config()) == nil)
        #expect(
            HarnessComputerUse.callRefusal(agentId: own.id, agent: own, config: config(), fromOpenChat: true) == nil
        )

        let inherits = agent()
        #expect(
            HarnessComputerUse.availabilityRefusal(
                agentId: inherits.id,
                agent: inherits,
                config: config(globalModel: "mlx/qwen3-vl-8b")
            ) == nil
        )
    }

    @Test func switchOffIsRefusedWithTheAgentGate() {
        let off = agent(enabled: false, ownModel: "mlx/qwen3-vl-8b")
        let refusal = HarnessComputerUse.callRefusal(agentId: off.id, agent: off, config: config(), fromOpenChat: true)
        let expected = ComputerUseKind.authorizationRefusal(agentId: off.id, agent: off)
        #expect(expected != nil)
        #expect(refusal == .notEnabled(expected ?? ""))

        let toolsOff = agent(toolsEnabled: false, ownModel: "mlx/qwen3-vl-8b")
        guard
            case .notEnabled = HarnessComputerUse.availabilityRefusal(
                agentId: toolsOff.id,
                agent: toolsOff,
                config: config()
            )
        else {
            Issue.record("Tools off must refuse")
            return
        }
        guard
            case .notEnabled = HarnessComputerUse.availabilityRefusal(
                agentId: Agent.defaultId,
                agent: nil,
                config: config(globalModel: "mlx/qwen3-vl-8b")
            )
        else {
            Issue.record("the Default agent never runs Computer Use")
            return
        }
    }

    @Test func noModelIsRefusedWithTheFix() {
        let atlas = agent(name: "Atlas")
        let refusal = HarnessComputerUse.callRefusal(
            agentId: atlas.id,
            agent: atlas,
            config: config(),
            fromOpenChat: true
        )
        #expect(refusal == .noModel(agentName: "Atlas"))
        let message = refusal?.message ?? ""
        #expect(message.contains("Agents > Atlas > Abilities > Subagents > Computer Use > Model"))
        #expect(message.contains("Models > Model Defaults > Computer Use Model"))
        #expect(!message.contains("\u{2014}") && !message.contains("\u{2013}"))
    }

    @Test func callsNotFromAnOpenChatAreRefused() {
        let atlas = agent(ownModel: "mlx/qwen3-vl-8b")
        let refusal = HarnessComputerUse.callRefusal(
            agentId: atlas.id,
            agent: atlas,
            config: config(),
            fromOpenChat: false
        )
        #expect(refusal == .notFromOpenChat)
        #expect(refusal?.message.contains("never from an automation, a channel, or the API") == true)
    }

    // MARK: - Model order

    @Test func modelOrderIsAgentThenModelDefaultsNeverTheChatModel() {
        var atlas = agent(ownModel: "agent/cu-model")
        atlas.defaultModel = "chat/model"
        let global = config(globalModel: "global/cu-model")
        #expect(HarnessComputerUse.configuredModel(agentId: atlas.id, agent: atlas, config: global) == "agent/cu-model")

        atlas.settings.subagentModelOverrides[cuId] = nil
        #expect(
            HarnessComputerUse.configuredModel(agentId: atlas.id, agent: atlas, config: global) == "global/cu-model"
        )
        #expect(HarnessComputerUse.configuredModel(agentId: atlas.id, agent: atlas, config: config()) == nil)
    }

    @Test func aHarnessAgentNeverFallsBackToAChatModel() {
        var consulted = false
        let harness = ComputerUseKind.fallbackModel(onHarness: true, parentModelName: "parent/model") {
            consulted = true
            return "agent/chat-model"
        }
        #expect(harness == nil)
        #expect(!consulted)
        #expect(
            ComputerUseKind.fallbackModel(onHarness: false, parentModelName: "parent/model") { "agent" }
                == "parent/model"
        )
        #expect(
            ComputerUseKind.fallbackModel(onHarness: false, parentModelName: nil) { "agent/chat-model" }
                == "agent/chat-model"
        )
    }

    @Test func resolutionWithNoModelFailsClosedWithTheHarnessMessage() async {
        let lease = await acquireSubagentStoreSandbox("harness-cu-no-model")
        defer { lease.release() }
        let message = HarnessComputerUse.noModelMessage(agentName: "Atlas")
        do {
            _ = try await SubagentModelResolution.resolve(
                capabilityId: cuId,
                agentId: nil,
                evalModel: nil,
                invokingParentModelName: nil,
                idleWaitSeconds: 1,
                deniedMessage: "denied",
                unavailableMessage: message,
                defaultModel: {
                    ComputerUseKind.fallbackModel(onHarness: true, parentModelName: nil) { "claude-code/opus" }
                }
            )
            Issue.record("a harness agent with no Computer Use model must not run")
        } catch SubagentError.unavailable(let thrown, _) {
            #expect(thrown == message)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    // MARK: - Open chat

    @Test func attendedTurnsNeedAWindowAPersonAndNoOtherReviewer() {
        #expect(HarnessBridgeCall.isAttendedTurn(hasWindow: true, personPresent: true, reviewsElsewhere: false))
        #expect(!HarnessBridgeCall.isAttendedTurn(hasWindow: false, personPresent: true, reviewsElsewhere: false))
        #expect(!HarnessBridgeCall.isAttendedTurn(hasWindow: true, personPresent: false, reviewsElsewhere: false))
        #expect(!HarnessBridgeCall.isAttendedTurn(hasWindow: true, personPresent: true, reviewsElsewhere: true))
    }

    @Test func computerUseBindsToTheChatOnlyDuringAnAttendedTurn() {
        let chatId = UUID()
        let runId = UUID()
        let grant = HarnessGrant(
            agentId: UUID(),
            chatId: chatId,
            allowsConfigWrites: false,
            allowedToolNames: nil,
            expiresAt: nil
        )
        let previous = HarnessBridgeCall.openChat
        HarnessBridgeCall.openChat = { $0 == chatId ? .init(folderRoot: nil) : nil }
        defer {
            HarnessBridgeCall.openChat = previous
            HarnessBridgeCall.endAttendedTurn(chatId: chatId, runId: runId)
        }

        #expect(HarnessBridgeCall.attendedScope(grant: grant, toolName: "computer_use") == nil, "open, no turn")
        HarnessBridgeCall.beginAttendedTurn(chatId: chatId, runId: runId)
        #expect(HarnessBridgeCall.attendedScope(grant: grant, toolName: "computer_use") == .init(folderRoot: nil))
        HarnessBridgeCall.endAttendedTurn(chatId: chatId, runId: UUID())
        #expect(HarnessBridgeCall.hasAttendedTurn(chatId: chatId), "another run can't end this turn's mark")

        HarnessBridgeCall.openChat = { _ in nil }
        #expect(HarnessBridgeCall.attendedScope(grant: grant, toolName: "computer_use") == nil, "window closed")

        HarnessBridgeCall.openChat = { $0 == chatId ? .init(folderRoot: nil) : nil }
        HarnessBridgeCall.endAttendedTurn(chatId: chatId, runId: runId)
        #expect(HarnessBridgeCall.attendedScope(grant: grant, toolName: "computer_use") == nil, "turn over")
        let unbound = HarnessGrant(
            agentId: UUID(),
            chatId: nil,
            allowsConfigWrites: false,
            allowedToolNames: nil,
            expiresAt: nil
        )
        #expect(HarnessBridgeCall.attendedScope(grant: unbound, toolName: "computer_use") == nil)
    }

    // MARK: - Live steps on the harness row

    /// The run's feed is keyed by the harness's tool-use id, so the chat's
    /// tool row shows it live; once the call's detail lands the row keeps the
    /// step log, as `setToolResult` does for a native row.
    @Test func aHarnessRowKeepsTheComputerUseStepLog() throws {
        let callId = "toolu_cu_\(UUID().uuidString.prefix(8))"
        let feed = SubagentFeed(
            toolCallId: callId,
            kindId: SubagentCapabilityRegistry.computerUse.id,
            title: "Open Notes"
        )
        SubagentFeedRegistry.shared.register(feed)
        defer { SubagentFeedRegistry.shared.unregister(toolCallId: callId) }
        #expect(SubagentFeedRegistry.shared.feed(for: callId) === feed)
        feed.emit(SubagentActivityEvent(step: 1, kind: .act, title: "Clicking New Note", success: true))
        feed.finish(success: true, summary: "Opened a new note")

        let turn = ChatTurn(role: .assistant, content: "")
        turn.noteRemoteToolStarted(callId: callId, name: "computer_use")
        turn.noteRemoteToolFinished(callId: callId, name: "computer_use", isError: false)
        turn.noteRemoteToolDetail(callId: callId, arguments: #"{"goal":"Open Notes"}"#, result: #"{"ok":true}"#)
        let log = try #require(turn.toolCallLogs[callId])
        #expect(log.events.map(\.title) == ["Clicking New Note"])
    }

    // MARK: - Browser Use

    @Test func browserUseStaysRefused() {
        let grant = HarnessGrant(
            agentId: UUID(),
            chatId: UUID(),
            allowsConfigWrites: true,
            allowedToolNames: nil,
            expiresAt: nil
        )
        #expect(!grant.permitsTool(BrowserUseTool.toolName))
        #expect(HarnessGrantStore.loopToolRefusal(grant, toolName: BrowserUseTool.toolName) != nil)
        #expect(HarnessToolSurface.filtered([BrowserUseTool.toolName, "computer_use"]) == ["computer_use"])
        #expect(HarnessGrantStore.loopToolRefusal(grant, toolName: "web_search") == nil)
    }

    // MARK: - Live surface

    @Test func theToolListAndCallsFollowTheSwitchAndModel() async {
        let lease = await acquireSubagentStoreSandbox("harness-cu-surface")
        defer { lease.release() }
        await SandboxTestLock.runWithStoragePaths {
            let manager = AgentManager.shared
            var atlas = Agent(
                name: "HarnessCU-\(UUID().uuidString.prefix(6))",
                agentAddress: "test-harness-cu-\(UUID().uuidString)"
            )
            atlas.settings.computerUseEnabled = true
            manager.add(atlas)
            let chatId = UUID()
            let grant = HarnessGrant(
                agentId: atlas.id,
                chatId: chatId,
                allowsConfigWrites: false,
                allowedToolNames: nil,
                expiresAt: nil
            )

            // Switch on, no model anywhere: not listed, refused by name.
            #expect(!HarnessToolSurface.names(agentId: atlas.id, allowsConfigWrites: false).contains("computer_use"))
            #expect(!HarnessGrantStore.agentPolicyAllows(grant, toolName: "computer_use"))
            #expect(
                HarnessGrantStore.loopToolRefusal(grant, toolName: "computer_use")
                    == HarnessComputerUse.noModelMessage(agentName: atlas.name)
            )

            // A model of its own: listed, and a call needs the open chat.
            atlas.settings.subagentModelOverrides[cuId] = "mlx/qwen3-vl-8b"
            manager.update(atlas)
            #expect(HarnessToolSurface.names(agentId: atlas.id, allowsConfigWrites: false).contains("computer_use"))
            #expect(HarnessGrantStore.agentPolicyAllows(grant, toolName: "computer_use"))
            #expect(
                HarnessGrantStore.loopToolRefusal(grant, toolName: "computer_use")
                    == HarnessComputerUse.Refusal.notFromOpenChat.message
            )

            let runId = UUID()
            let previous = HarnessBridgeCall.openChat
            HarnessBridgeCall.openChat = { $0 == chatId ? .init(folderRoot: nil) : nil }
            HarnessBridgeCall.beginAttendedTurn(chatId: chatId, runId: runId)
            #expect(HarnessGrantStore.loopToolRefusal(grant, toolName: "computer_use") == nil)
            HarnessBridgeCall.endAttendedTurn(chatId: chatId, runId: runId)
            HarnessBridgeCall.openChat = previous

            // Switch off: gone again, whatever the model.
            atlas.settings.computerUseEnabled = false
            manager.update(atlas)
            #expect(!HarnessToolSurface.names(agentId: atlas.id, allowsConfigWrites: false).contains("computer_use"))
            #expect(!HarnessGrantStore.agentPolicyAllows(grant, toolName: "computer_use"))

            _ = await manager.delete(id: atlas.id)
        }
    }
}
