//
//  HarnessToolSurfaceTests.swift
//  osaurusTests
//
//  The Osaurus tools an agent's harness process is offered over the bridge.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct HarnessToolSurfaceTests {

    @Test func neverListsWhatOnlyOsaurusLoopCanRunOrShow() {
        let kept: Set<String> = ["status", "run_workflow", "osaurus_inspect", "web_search"]
        let dropped: Set<String> = HarnessGrantStore.deniedToolNames
            .union(HarnessGrantStore.refusedLoopToolNames)
            .union(ToolRegistry.externallyDeniedToolNames)
            .union(ToolRegistry.capabilityToolNames)
            .union(["configurator_handoff", "architect_handoff", "share_artifact", "image", "video", "render_chart"])
        #expect(HarnessToolSurface.filtered(kept.union(dropped)) == kept)
        #expect(ToolRegistry.externallyDeniedToolNames.contains("file_write"))
    }

    @Test func defaultAgentGetsItsRoutingSurfaceAndInspectTools() {
        let names = HarnessToolSurface.names(agentId: Agent.defaultId, allowsConfigWrites: false)
        #expect(names.contains(StatusTool.toolName))
        #expect(names.contains("osaurus_inspect"))
        #expect(names.contains("osaurus_help"))
        #expect(!names.contains("osaurus_config"))
        #expect(names.contains("clarify"))
        for denied in ["configurator_handoff", "architect_handoff", "spawn_agent", "share_artifact"] {
            #expect(!names.contains(denied), "\(denied) must not reach a harness")
        }
        #expect(names.isDisjoint(with: ToolRegistry.externallyDeniedToolNames))
    }

    @Test func configWritesFollowTheOptIn() {
        #expect(HarnessToolSurface.names(agentId: Agent.defaultId, allowsConfigWrites: true).contains("osaurus_config"))
    }

    @Test func aCustomAgentWithToolsOffGetsNothing() async {
        await SandboxTestLock.runWithStoragePaths {
            let manager = AgentManager.shared
            let agent = Agent(
                name: "HarnessSurfaceToolsOff-\(UUID().uuidString.prefix(6))",
                agentAddress: "test-harness-surface-\(UUID().uuidString)",
                toolsEnabled: false
            )
            manager.add(agent)
            #expect(HarnessToolSurface.names(agentId: agent.id, allowsConfigWrites: false).isEmpty)
            _ = await manager.delete(id: agent.id)
        }
    }

    @Test func aCustomAgentGetsItsBuiltInsWithoutLoopTools() async {
        await SandboxTestLock.runWithStoragePaths {
            let manager = AgentManager.shared
            let agent = Agent(
                name: "HarnessSurface-\(UUID().uuidString.prefix(6))",
                agentAddress: "test-harness-surface-\(UUID().uuidString)"
            )
            manager.add(agent)
            let names = HarnessToolSurface.names(agentId: agent.id, allowsConfigWrites: false)
            let builtIn = Set(
                SystemPromptComposer.resolveTools(agentId: agent.id, executionMode: .none).map(\.function.name))
            #expect(HarnessToolSurface.filtered(builtIn).isSubset(of: names))
            #expect(names.contains("osaurus_inspect"))
            #expect(names.contains("clarify"))
            for denied in ["todo", "complete", "capabilities", "share_artifact", "run_workflow", "status"] {
                #expect(!names.contains(denied), "\(denied) must not reach a custom agent's harness")
            }
            _ = await manager.delete(id: agent.id)
        }
    }

    /// Manual tool mode keeps the built-in loop's lifecycle tools to the
    /// ticked names, but `clarify` has its own switch, and Claude Code reads
    /// its tool list once per process.
    @Test func aManualModeAgentGetsClarifyByItsOwnSwitch() async {
        await SandboxTestLock.runWithStoragePaths {
            let manager = AgentManager.shared
            var settings = AgentSettings.defaultDisabled
            settings.clarifyEnabled = true
            let agent = Agent(
                name: "HarnessSurfaceManual-\(UUID().uuidString.prefix(6))",
                agentAddress: "test-harness-surface-\(UUID().uuidString)",
                toolSelectionMode: .manual,
                manualToolNames: ["web_search"],
                settings: settings
            )
            manager.add(agent)
            let names = HarnessToolSurface.names(agentId: agent.id, allowsConfigWrites: false)
            #expect(names.contains("clarify"))

            // The same set becomes the token's scope, the `osaurus mcp
            // --tools` proxy filter, and Claude Code's --allowedTools.
            let directory = try? HarnessFixtures.temporaryDirectory("surface-clarify")
            defer { if let directory { try? FileManager.default.removeItem(at: directory) } }
            var context = HarnessFixtures.context(
                runtime: .builtInClaudeCode,
                agentId: agent.id,
                workingDirectory: directory ?? FileManager.default.temporaryDirectory,
                osaurusCLIPath: "/Apps/osaurus",
                apiBase: "http://127.0.0.1:1337/v1",
                serverReachable: true,
                sessionMode: .forceNew
            )
            context.osaurusToolNames = names
            let adapter = ClaudeCodeHarnessAdapter(runtime: .builtInClaudeCode)
            #expect(adapter.tokenToolScope(context: context)?.contains("clarify") == true)
            if let plan = try? adapter.launchPlan(context: context, token: "osh_token") {
                defer { for url in plan.temporaryFiles { try? FileManager.default.removeItem(at: url) } }
                let args = plan.spec.arguments
                let allowedIndex = args.firstIndex(of: "--allowedTools").map { $0 + 1 }
                let allowed = allowedIndex.map { args[$0].split(separator: ",").map(String.init) } ?? []
                #expect(allowed.contains("mcp__osaurus__clarify"))
                let mcpIndex = args.firstIndex(of: "--mcp-config").map { $0 + 1 }
                let mcpJSON = mcpIndex.flatMap { try? String(contentsOfFile: args[$0], encoding: .utf8) } ?? ""
                #expect(mcpJSON.contains("clarify"))
            } else {
                Issue.record("launch plan failed")
            }

            var off = agent
            off.settings.clarifyEnabled = false
            manager.update(off)
            #expect(!HarnessToolSurface.names(agentId: agent.id, allowsConfigWrites: false).contains("clarify"))
            _ = await manager.delete(id: agent.id)
        }
    }
}
