// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

/// `POST /agents/{id}/dispatch` to the Default agent: only with the owner's
/// all-agents key, and only while it runs on a harness.
@Suite(.serialized)
@MainActor
struct DefaultAgentDispatchTests {
    private struct Answer {
        let status: Int
        let body: String
        var isRefusal: Bool { status != 202 }
    }

    private struct Fixtures {
        let port: Int
        let cliToken: String
        let ownerKey: String
        let scopedKey: String

        func dispatch(
            _ agent: UUID,
            session: UUID? = nil,
            headers: [String: String]
        ) async throws -> Answer {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/agents/\(agent.uuidString)/dispatch")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            var body = ["prompt": "status"]
            body["osaurus_session_id"] = session?.uuidString
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            return Answer(
                status: (response as? HTTPURLResponse)?.statusCode ?? -1,
                body: String(decoding: data, as: UTF8.self)
            )
        }

        var owner: [String: String] { ["Authorization": "Bearer \(ownerKey)"] }
    }

    /// A server with the Default agent on a harness that quits at once.
    private func withServer(onHarness: Bool = true, _ body: (Fixtures) async throws -> Void) async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            let directory = try HarnessFixtures.temporaryDirectory("default-dispatch")
            let script = try HarnessFixtures.writeExecutable("#!/bin/sh\nexit 1\n", named: "claude", in: directory)
            let runtime = HarnessRuntime(name: "Fake Claude", kind: .claudeCode, executable: script.path)
            HarnessRuntimeStore.shared.upsert(runtime)
            AgentManager.shared.updateRuntime(onHarness ? .harness(runtime.id) : .builtIn, for: Agent.defaultId)
            let address = try AgentKey.deriveAddress(masterKey: TestKeys.alicePrivateKey, index: 9)
            let store = makeChatsRouteCLIAccessStore()
            let server = try await startChatsRouteTestServer(
                validator: APIKeyValidator(
                    agentAddresses: [address],
                    masterAddress: TestKeys.aliceAddress,
                    effectiveWhitelist: [TestKeys.aliceAddress.lowercased(), address.lowercased()],
                    revocationSnapshot: RevocationSnapshot(revokedKeys: [], counterThresholds: [:]),
                    hasKeys: true
                ),
                trustLoopback: true,
                cliAccessStore: store,
                allowedOrigins: ["https://allowed.example"]
            )
            let result: Result<Void, any Error>
            do {
                let agentKey = AgentKey.derive(masterKey: TestKeys.alicePrivateKey, index: 9)
                try await body(
                    Fixtures(
                        port: server.port,
                        cliToken: store.mint(label: "dispatch"),
                        ownerKey: TokenBuilder.build(
                            privateKey: TestKeys.alicePrivateKey,
                            iss: TestKeys.aliceAddress,
                            aud: TestKeys.aliceAddress
                        ),
                        scopedKey: TokenBuilder.build(privateKey: agentKey, iss: address, aud: address)
                    )
                )
                result = .success(())
            } catch { result = .failure(error) }
            await server.shutdown()
            AgentManager.shared.updateRuntime(.builtIn, for: Agent.defaultId)
            HarnessRuntimeStore.shared.remove(id: runtime.id)
            SyncService.shared.close()
            try? FileManager.default.removeItem(at: directory)
            try result.get()
        }
    }

    private func storedChat(agent: UUID) -> UUID {
        let chat = ChatSessionData(
            id: UUID(),
            title: "Setup",
            createdAt: Date(),
            updatedAt: Date(),
            turns: [
                ChatTurnData(role: .user, content: "first", createdAt: Date()),
                ChatTurnData(role: .assistant, content: "answer", createdAt: Date(), completedAt: Date()),
            ],
            agentId: agent
        )
        ChatSessionsManager.shared.save(chat)
        return chat.id
    }

    @Test("the owner's key starts a new chat and continues one")
    func ownerKey() async throws {
        try await withServer { server in
            let chat = storedChat(agent: Agent.defaultId)
            for session in [nil, chat] {
                let answer = try await server.dispatch(Agent.defaultId, session: session, headers: server.owner)
                #expect(answer.status == 202, "\(answer.body)")
                let json = try #require(
                    try JSONSerialization.jsonObject(with: Data(answer.body.utf8)) as? [String: Any]
                )
                let id = try #require((json["id"] as? String).flatMap(UUID.init(uuidString:)))
                if let session { #expect(id == session) }
                #expect(BackgroundTaskManager.shared.backgroundTasks[id]?.agentId == Agent.defaultId)
                BackgroundTaskManager.shared.cancelTask(id)
                BackgroundTaskManager.shared.finalizeTask(id)
                await HarnessSessionManager.shared.close(chatId: id)
            }
        }
    }

    @Test("every other caller is refused, for a new chat and for a chat it names")
    func otherCallers() async throws {
        try await withServer { server in
            let harness = HarnessGrantStore.shared.mint(
                agentId: Agent.defaultId,
                chatId: UUID(),
                allowsConfigWrites: true
            )
            defer { HarnessGrantStore.shared.revoke(harness) }
            let app = LocalAPIKeyPolicy.appSessionToken
            let relay = HTTPHandler.relayOriginHeaderName
            let callers: [(String, [String: String])] = [
                ("nobody", [:]),
                ("the CLI token", [CLIAccessStore.headerName: server.cliToken]),
                ("the app token", [LocalAPIKeyPolicy.appTokenHeaderName: app]),
                ("an agent's key", ["Authorization": "Bearer \(server.scopedKey)"]),
                ("a harness token", [HarnessGrantStore.headerName: harness]),
                ("a harness token as a bearer", ["Authorization": "Bearer \(harness)"]),
                ("a browser page", server.owner.merging(["Origin": "https://allowed.example"]) { $1 }),
                ("plaintext from the relay", server.owner.merging([relay: "1"]) { $1 }),
            ]
            let chat = storedChat(agent: Agent.defaultId)
            let before = Set(BackgroundTaskManager.shared.backgroundTasks.keys)
            for (name, headers) in callers {
                for session in [nil, chat] {
                    let answer = try await server.dispatch(Agent.defaultId, session: session, headers: headers)
                    #expect(answer.isRefusal, "\(name): \(answer.status) \(answer.body)")
                }
            }
            #expect(Set(BackgroundTaskManager.shared.backgroundTasks.keys) == before, "nothing started")
        }
    }

    @Test("a workspace key is refused")
    func workspaceKey() async throws {
        let agentKey = AgentKey.derive(masterKey: TestKeys.alicePrivateKey, index: 9)
        let address = try AgentKey.deriveAddress(masterKey: TestKeys.alicePrivateKey, index: 9)
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let token = try TokenBuilder.build(privateKey: agentKey, iss: address, aud: address, nonce: nonce)
        WorkspaceAgentAccessHost.shared.nonceIndex.insert(nonce)
        defer { WorkspaceAgentAccessHost.shared.nonceIndex.remove(nonce) }
        try await withServer { server in
            let answer = try await server.dispatch(Agent.defaultId, headers: ["Authorization": "Bearer \(token)"])
            #expect(answer.isRefusal, "\(answer.body)")
        }
    }

    @Test("every other built-in stays refused, and so does Default on Osaurus's own loop")
    func otherBuiltIns() async throws {
        try await withServer { server in
            for agent in [Agent.architectId] + Agent.hiddenBuiltInAgentIds {
                for session in [nil, storedChat(agent: agent)] {
                    let answer = try await server.dispatch(agent, session: session, headers: server.owner)
                    #expect(answer.isRefusal, "\(agent): \(answer.status) \(answer.body)")
                }
            }
            #expect(!DispatchSessionContinuation.reachesDefaultAgent(nil, holdsAllAgentsKey: true))
        }
        try await withServer(onHarness: false) { server in
            let answer = try await server.dispatch(Agent.defaultId, headers: server.owner)
            #expect(answer.isRefusal, "\(answer.status) \(answer.body)")
        }
    }

    @Test("no other surface reaches the Default agent")
    func otherSurfaces() async throws {
        try await withServer { _ in
            for source in [SessionSource.plugin, .channel, .automation, .chat, .http] {
                let handle = await BackgroundTaskManager.shared.dispatchChat(
                    DispatchRequest(prompt: "hi", agentId: Agent.defaultId, source: source)
                )
                #expect(handle == nil, "\(source)")
            }
        }
    }

    @Test("its settings change raises a card only this Mac can answer")
    func settingsCard() async throws {
        try await ChatHistoryTestStorage.run {
            ConfigurationDomainBootstrap.registerBuiltIns()
            ToolPermissionPromptService.resetForTesting()
            defer { ToolPermissionPromptService.resetForTesting() }
            let name = "phone-card-probe-\(UUID().uuidString.prefix(8))"
            let yaml = "version: 1\nmcp_servers:\n  - name: \(name)\n    url: https://mcp.example.com/sse\n"
            let arguments = String(
                decoding: try JSONSerialization.data(withJSONObject: ["action": "apply", "yaml": yaml]),
                as: UTF8.self
            )
            let grant = HarnessGrant(
                agentId: Agent.defaultId,
                chatId: UUID(),
                allowsConfigWrites: true,
                allowedToolNames: nil,
                expiresAt: nil
            )
            let presenter: ToolPermissionPromptService.TestPresenter = { _, _, _ in }
            let call = ToolPermissionPromptService.$presentationOverrideForTests.withValue(presenter) {
                Task {
                    try await HTTPHandler.executeBridgeCall(
                        toolName: "osaurus_config",
                        argumentsJSON: arguments,
                        grant: grant,
                        attended: nil,
                        toolCallId: nil
                    )
                }
            }
            for _ in 0 ..< 1000 where ToolPermissionPromptService.presentedPromptIDForTesting == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
            let id = try #require(ToolPermissionPromptService.presentedPromptIDForTesting)
            #expect(ToolPermissionPromptService.ownerPrompts.isEmpty, "not on the phone's list")
            #expect(AttentionCenter.shared.item(id: id).map { !$0.actions.contains(.approve) } ?? true)
            #expect(ConfigApprovalQueue.shared.pending.isEmpty)
            ToolPermissionPromptService.resolveForTesting(id: id, outcome: .denied)
            let result = try await call.value
            #expect(ToolEnvelope.isError(result), "\(result)")
            #expect(!MCPProviderManager.shared.configuration.providers.contains { $0.name == name })
        }
    }
}
