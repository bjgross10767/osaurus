//
//  ChatsRouteTests.swift
//  OsaurusCoreTests
//
//  `GET /chats`: chat metadata for the owner on this Mac, refused to
//  everyone else the way the other locked routes refuse them, and never
//  carrying message content.
//

import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

@testable import OsaurusCore

// MARK: - Query parsing and row shape

struct ChatsRouteQueryTests {
    @Test func defaults() throws {
        let query = try ChatMetadataListing.parseQuery([:]).get()
        #expect(query == ChatMetadataListing.Query(updatedSince: nil, includeArchived: false, limit: 200))
    }

    @Test func parsesEveryParameter() throws {
        let query = try ChatMetadataListing.parseQuery([
            "updated_since": "2026-12-01T10:00:00Z", "include_archived": "true", "limit": "1000",
        ]).get()
        #expect(query.updatedSince == ChatMetadataListing.parseDate("2026-12-01T10:00:00.000Z"))
        #expect(query.includeArchived)
        #expect(query.limit == 1000)
    }

    @Test(arguments: [
        ["updated_since": "yesterday"],
        ["updated_since": ""],
        ["include_archived": "yes"],
        ["limit": "0"],
        ["limit": "1001"],
        ["limit": "ten"],
    ])
    func refusesBadValues(_ items: [String: String]) {
        guard case .failure(let error) = ChatMetadataListing.parseQuery(items) else {
            Issue.record("\(items) parsed")
            return
        }
        #expect(!error.reason.isEmpty)
    }

    @Test func rowCarriesOnlyMetadata() {
        let project = UUID()
        let session = ChatSessionData(
            title: "Trip plan",
            selectedModel: "some-model",
            turns: [ChatTurnData(role: .user, content: "secret prompt text")],
            source: .chat,
            archived: true,
            folderPath: "/Users/someone/private",
            projectId: project
        )
        let row = ChatMetadataListing.row(for: session) { $0 == Agent.defaultId ? "Orchestrator" : nil }
        #expect(
            Set(row.keys) == [
                "id", "title", "agent_id", "agent_name", "created_at", "updated_at", "archived", "source",
                "project_id",
            ]
        )
        #expect(row["agent_id"] as? String == Agent.defaultId.uuidString)
        #expect(row["agent_name"] as? String == "Orchestrator")
        #expect(row["project_id"] as? String == project.uuidString)
        #expect(row["archived"] as? Bool == true)
        #expect(row["source"] as? String == "chat")
    }
}

// MARK: - HTTP

@Suite(.serialized)
struct ChatsRouteTests {
    private static func get(
        _ server: ChatsRouteTestServer,
        _ pathAndQuery: String,
        headers: [String: String] = [:]
    ) async throws -> (status: Int, body: String) {
        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)\(pathAndQuery)")!)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, String(decoding: data, as: UTF8.self))
    }

    private static func chats(_ body: String) throws -> (rows: [[String: Any]], truncated: Bool) {
        let object = try #require(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        let rows = try #require(object["chats"] as? [[String: Any]])
        let truncated = try #require(object["truncated"] as? Bool)
        return (rows, truncated)
    }

    private static func masterToken() throws -> String {
        try TokenBuilder.build(
            privateKey: TestKeys.alicePrivateKey,
            iss: TestKeys.aliceAddress,
            aud: TestKeys.aliceAddress
        )
    }

    /// A validator that knows Alice's master and one derived agent, and an
    /// agent-scoped (non-owner) token for that agent.
    private static func agentScopedFixture(workspaceMinted: Bool) throws -> (
        validator: APIKeyValidator, token: String, nonce: String
    ) {
        let agent = try AgentKey.deriveAddress(masterKey: TestKeys.alicePrivateKey, index: 3)
        let agentKey = AgentKey.derive(masterKey: TestKeys.alicePrivateKey, index: 3)
        let validator = APIKeyValidator(
            agentAddresses: [agent],
            masterAddress: TestKeys.aliceAddress,
            effectiveWhitelist: [TestKeys.aliceAddress.lowercased(), agent.lowercased()],
            revocationSnapshot: RevocationSnapshot(revokedKeys: [], counterThresholds: [:]),
            hasKeys: true
        )
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let token = try TokenBuilder.build(privateKey: agentKey, iss: agent, aud: agent, nonce: nonce)
        if workspaceMinted { WorkspaceAgentAccessHost.shared.nonceIndex.insert(nonce) }
        return (validator, token, nonce)
    }

    @Test func refusesEveryoneButTheOwnerOnThisMac() async throws {
        let store = makeChatsRouteCLIAccessStore()
        let cliToken = store.mint(label: "chats")
        let relay = HTTPHandler.relayOriginHeaderName
        let master = try Self.masterToken()

        for trustLoopback in [true, false] {
            let server = try await startChatsRouteTestServer(
                validator: .forAlice(),
                trustLoopback: trustLoopback,
                cliAccessStore: store
            )
            defer { Task { await server.shutdown() } }

            let none = try await Self.get(server, "/chats")
            #expect(none.status == 401, "no token: \(none.body)")
            #expect(none.body.contains("authentication_error"))

            let wrong = try await Self.get(
                server,
                "/chats",
                headers: [CLIAccessStore.headerName: "osc_not-a-real-token"]
            )
            #expect(wrong.status == 401, "wrong CLI token: \(wrong.body)")

            let wrongKey = try await Self.get(server, "/chats", headers: ["Authorization": "Bearer osk-v1.bogus"])
            #expect(wrongKey.status == 401, "wrong key: \(wrongKey.body)")

            let relayedCLI = try await Self.get(
                server,
                "/chats",
                headers: [CLIAccessStore.headerName: cliToken, relay: "1"]
            )
            #expect(relayedCLI.status == 401, "relayed CLI token: \(relayedCLI.body)")

            let relayedOwner = try await Self.get(
                server,
                "/chats",
                headers: ["Authorization": "Bearer \(master)", relay: "1"]
            )
            #expect(relayedOwner.status == 403, "relayed owner key: \(relayedOwner.body)")
            #expect(relayedOwner.body.contains("loopback"))

            let browser = try await Self.get(
                server,
                "/chats",
                headers: [CLIAccessStore.headerName: cliToken, "Origin": "https://evil.example"]
            )
            #expect(browser.status == 403, "browser page: \(browser.body)")

            let viaV1 = try await Self.get(server, "/v1/chats")
            #expect(viaV1.status == 401)
        }
    }

    @Test(arguments: [false, true])
    func refusesANonOwnerKey(workspaceMinted: Bool) async throws {
        let fixture = try Self.agentScopedFixture(workspaceMinted: workspaceMinted)
        defer { WorkspaceAgentAccessHost.shared.nonceIndex.remove(fixture.nonce) }
        for trustLoopback in [true, false] {
            let server = try await startChatsRouteTestServer(validator: fixture.validator, trustLoopback: trustLoopback)
            let result = try await Self.get(server, "/chats", headers: ["Authorization": "Bearer \(fixture.token)"])
            await server.shutdown()
            #expect(result.status == 403, "\(result.status): \(result.body)")
            #expect(result.body.contains("agent_scope_denied"), "\(result.body)")
        }
    }

    @MainActor
    @Test func listsMetadataForTheApprovedCLI() async throws {
        try await ChatHistoryTestStorage.run {
            let db = ConversationStores.current
            try db.open()
            let now = Date()
            let turns = [
                ChatTurnData(role: .user, content: "PROMPT-MARKER please help"),
                ChatTurnData(role: .assistant, content: "REPLY-MARKER sure"),
            ]
            let project = UUID()
            let newest = ChatSessionData(
                title: "Newest",
                createdAt: now.addingTimeInterval(-500),
                updatedAt: now.addingTimeInterval(-10),
                turns: turns,
                folderPath: "/Users/someone/FOLDER-MARKER",
                projectId: project
            )
            let middle = ChatSessionData(
                title: "Middle",
                createdAt: now.addingTimeInterval(-2000),
                updatedAt: now.addingTimeInterval(-100),
                turns: turns
            )
            let oldest = ChatSessionData(
                title: "Oldest",
                createdAt: now.addingTimeInterval(-2000),
                updatedAt: now.addingTimeInterval(-1000),
                turns: turns
            )
            let archived = ChatSessionData(
                title: "Archived",
                createdAt: now.addingTimeInterval(-2000),
                updatedAt: now.addingTimeInterval(-50),
                turns: turns,
                archived: true
            )
            for session in [newest, middle, oldest, archived] { try db.saveSession(session) }

            let store = makeChatsRouteCLIAccessStore()
            let token = store.mint(label: "chats")
            let auth = [CLIAccessStore.headerName: token]
            let server = try await startChatsRouteTestServer(
                validator: .empty,
                trustLoopback: false,
                cliAccessStore: store
            )
            defer { Task { await server.shutdown() } }

            let all = try await Self.get(server, "/chats", headers: auth)
            #expect(all.status == 200, "\(all.body)")
            let listed = try Self.chats(all.body)
            let titles = listed.rows.compactMap { $0["title"] as? String }
            #expect(titles == ["Newest", "Middle", "Oldest"], "archived excluded by default, newest first")
            #expect(!listed.truncated)
            for marker in ["PROMPT-MARKER", "REPLY-MARKER", "FOLDER-MARKER", "turns", "content", "folder"] {
                #expect(!all.body.contains(marker), "body leaked \(marker)")
            }
            let first = try #require(listed.rows.first)
            #expect(first["id"] as? String == newest.id.uuidString)
            #expect(first["project_id"] as? String == project.uuidString)
            #expect(first["agent_id"] as? String == Agent.defaultId.uuidString)
            #expect(first["archived"] as? Bool == false)
            #expect(first["source"] as? String == "chat")
            #expect((first["updated_at"] as? String).flatMap(ChatMetadataListing.parseDate) != nil)

            let withArchived = try Self.chats(
                try await Self.get(server, "/v1/chats?include_archived=true", headers: auth).body
            )
            #expect(
                withArchived.rows.compactMap { $0["title"] as? String } == ["Newest", "Archived", "Middle", "Oldest"]
            )

            let since = ChatMetadataListing.formatDate(now.addingTimeInterval(-200))
            let recent = try Self.chats(
                try await Self.get(
                    server,
                    "/chats?updated_since=\(since.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)",
                    headers: auth
                ).body
            )
            #expect(recent.rows.compactMap { $0["title"] as? String } == ["Newest", "Middle"])

            let limited = try Self.chats(try await Self.get(server, "/chats?limit=2", headers: auth).body)
            #expect(limited.rows.compactMap { $0["title"] as? String } == ["Newest", "Middle"])
            #expect(limited.truncated)

            for bad in ["/chats?limit=5000", "/chats?updated_since=soon", "/chats?include_archived=maybe"] {
                let result = try await Self.get(server, bad, headers: auth)
                #expect(result.status == 400, "\(bad): \(result.status) \(result.body)")
            }
        }
    }
}

// MARK: - Test server

private func makeChatsRouteCLIAccessStore() -> CLIAccessStore {
    CLIAccessStore(
        fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-access-\(UUID().uuidString).json")
    )
}

private struct ChatsRouteTestServer {
    let group: MultiThreadedEventLoopGroup
    let channel: Channel
    let lease: HTTPServerTestLease
    let host: String
    let port: Int

    func shutdown() async {
        _ = try? await channel.close()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            group.shutdownGracefully { _ in cont.resume() }
        }
        await lease.release()
    }
}

private func startChatsRouteTestServer(
    validator: APIKeyValidator,
    trustLoopback: Bool,
    cliAccessStore: CLIAccessStore = makeChatsRouteCLIAccessStore()
) async throws -> ChatsRouteTestServer {
    let config = ServerConfiguration.default
    let lease = await HTTPServerTestLock.shared.acquire()
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    do {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(
                        HTTPHandler(
                            configuration: config,
                            apiKeyValidator: validator,
                            eventLoop: channel.eventLoop,
                            trustLoopback: trustLoopback,
                            peerInferenceSharingProvider: { false },
                            cliAccessStore: cliAccessStore,
                            cliAccessPrompter: CLIAccessPrompter { _, _, _ in .denied }
                        )
                    )
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
        let ch = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        return ChatsRouteTestServer(
            group: group,
            channel: ch,
            lease: lease,
            host: "127.0.0.1",
            port: ch.localAddress?.port ?? 0
        )
    } catch {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            group.shutdownGracefully { _ in cont.resume() }
        }
        await lease.release()
        throw error
    }
}
