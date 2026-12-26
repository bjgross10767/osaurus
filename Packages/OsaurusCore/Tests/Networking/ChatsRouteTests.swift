//
//  ChatsRouteTests.swift
//  OsaurusCoreTests
//
//  `GET /chats`: chat metadata for the owner, refused to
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
        ["q": String(repeating: "x", count: 201)],
    ])
    func refusesBadValues(_ items: [String: String]) {
        guard case .failure(let error) = ChatMetadataListing.parseQuery(items) else {
            Issue.record("\(items) parsed")
            return
        }
        #expect(!error.reason.isEmpty)
    }

    @Test func parsesSearch() throws {
        #expect(try ChatMetadataListing.parseQuery(["q": "  Trip  "]).get().search == "Trip")
        #expect(try ChatMetadataListing.parseQuery(["q": "   "]).get().search == nil)
        let longest = String(repeating: "x", count: ChatMetadataListing.maxSearchLength)
        #expect(try ChatMetadataListing.parseQuery(["q": longest]).get().search == longest)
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
        let row = ChatMetadataListing.row(
            for: session,
            agents: .init(names: [Agent.defaultId: "Orchestrator"])
        )
        let keys: Set<String> = [
            "id", "title", "agent_id", "agent_name", "model", "coder_model", "effort", "created_at",
            "updated_at", "archived", "pinned", "source", "project_id", "waiting_messages", "running_subagents",
        ]
        #expect(Set(row.keys) == keys)
        // Only for a caller who may read the chat.
        let owner = ChatMetadataListing.row(for: session, agents: .init(), replies: .init())
        #expect(Set(owner.keys) == keys.union(["replying", "reply_id"]))
        #expect(row["model"] as? String == "some-model")
        #expect(row["coder_model"] is NSNull && row["effort"] is NSNull, "not a Claude Code agent")
        #expect(row["agent_id"] as? String == Agent.defaultId.uuidString)
        #expect(row["agent_name"] as? String == "Orchestrator")
        #expect(row["project_id"] as? String == project.uuidString)
        #expect(row["archived"] as? Bool == true)
        #expect(row["source"] as? String == "chat")
    }

    @Test func rowNamesTheCoderModelForClaudeCodeAgents() {
        let agent = UUID()
        let agents = ChatMetadataListing.Agents(
            names: [agent: "Coder"],
            claudeCode: [agent: ClaudeCodeAgentConfig(model: "opus", effort: "High")]
        )
        let harness = ChatMetadataListing.row(for: ChatSessionData(agentId: agent), agents: agents)
        #expect(harness["model"] is NSNull, "no model picked")
        #expect(harness["coder_model"] as? String == "opus")
        #expect(harness["effort"] as? String == "high")

        let unset = ChatMetadataListing.Agents(claudeCode: [agent: ClaudeCodeAgentConfig()])
        let defaults = ChatMetadataListing.row(for: ChatSessionData(agentId: agent), agents: unset)
        #expect(defaults["coder_model"] as? String == "sonnet", "the model it launches with")
        #expect(defaults["effort"] is NSNull, "the CLI's own default")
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

    @Test func refusesEveryoneButTheOwner() async throws {
        let store = makeChatsRouteCLIAccessStore()
        let cliToken = store.mint(label: "chats")
        let relay = HTTPHandler.relayOriginHeaderName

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

            // The all-agents key is accepted from anywhere: ChatsAPIRouteTests.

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

    /// `q` matches a title or message text, case-insensitively, and keeps
    /// the archive filter and the limit. Message text only for the owner's
    /// all-agents key: the CLI and app tokens match titles, so the list
    /// can't probe what a chat says.
    @MainActor
    @Test func searchesTitlesAndMessages() async throws {
        try await ChatHistoryTestStorage.run {
            let db = ConversationStores.current
            try db.open()
            let now = Date()
            func chat(_ title: String, _ text: String, age: TimeInterval, archived: Bool = false) -> ChatSessionData {
                ChatSessionData(
                    title: title,
                    updatedAt: now.addingTimeInterval(-age),
                    turns: [ChatTurnData(role: .user, content: text), ChatTurnData(role: .assistant, content: "ok")],
                    archived: archived
                )
            }
            let sessions = [
                chat("Lisbon trip", "where to eat", age: 10),
                chat("Dinner", "Book a table in LISBON tonight", age: 20),
                chat("Old Lisbon notes", "nothing", age: 30, archived: true),
                chat("Groceries", "milk and eggs", age: 40),
            ]
            for session in sessions { try db.saveSession(session) }

            let store = makeChatsRouteCLIAccessStore()
            let cli = [CLIAccessStore.headerName: store.mint(label: "chats")]
            let app = [LocalAPIKeyPolicy.appTokenHeaderName: LocalAPIKeyPolicy.appSessionToken]
            let auth = try ChatsAPIRouteTests.ownerKey()
            let server = try await startChatsRouteTestServer(
                validator: .forAlice(),
                trustLoopback: true,
                cliAccessStore: store
            )
            defer { Task { await server.shutdown() } }
            func titles(
                _ query: String,
                as headers: [String: String]? = nil
            ) async throws -> (titles: [String], truncated: Bool) {
                let result = try await Self.get(server, "/chats?\(query)", headers: headers ?? auth)
                #expect(result.status == 200, "\(query): \(result.body)")
                let listed = try Self.chats(result.body)
                return (listed.rows.compactMap { $0["title"] as? String }, listed.truncated)
            }

            // The store stamps each save's time, so chats saved together tie
            // on updated_at and come back in id order: compare as sets.
            #expect(Set(try await titles("q=lisbon").titles) == ["Lisbon trip", "Dinner"], "title or body, any case")
            #expect(try await titles("q=TRIP").titles == ["Lisbon trip"])
            #expect(try await titles("q=eggs").titles == ["Groceries"])
            #expect(try await titles("q=zanzibar").titles.isEmpty)
            let withArchived = try await titles("q=lisbon&include_archived=true").titles
            #expect(Set(withArchived) == ["Lisbon trip", "Dinner", "Old Lisbon notes"])
            let limited = try await titles("q=lisbon&limit=1")
            #expect(limited.titles.count == 1 && ["Lisbon trip", "Dinner"].contains(limited.titles[0]))
            #expect(limited.truncated)
            #expect(try await titles("q=%20%20").titles.count == 3, "a blank q filters nothing")

            for (name, token) in [("cli", cli), ("app", app)] {
                #expect(try await titles("q=lisbon", as: token).titles == ["Lisbon trip"], "\(name): titles only")
                #expect(try await titles("q=eggs", as: token).titles.isEmpty, "\(name): no message search")
                #expect(try await titles("q=TRIP", as: token).titles == ["Lisbon trip"], "\(name)")
            }

            let long = String(repeating: "a", count: ChatMetadataListing.maxSearchLength + 1)
            let tooLong = try await Self.get(server, "/chats?q=\(long)", headers: auth)
            #expect(tooLong.status == 400, "\(tooLong.body)")
            #expect(tooLong.body.contains("invalid_request_error"))
        }
    }

    /// A chat row names its selected model; a Claude Code harness agent's
    /// chat also its coder model and effort, in the list and the detail.
    @MainActor
    @Test func rowsCarryModels() async throws {
        try await ChatHistoryTestStorage.run {
            let db = ConversationStores.current
            try db.open()
            let runtime = HarnessRuntimeStore.shared.ensureClaudeCodeRuntime()
            let coder = Agent(
                name: "Coder \(UUID().uuidString)",
                claudeCode: ClaudeCodeAgentConfig(model: "opus", effort: "xhigh"),
                runtime: .harness(runtime.id)
            )
            AgentManager.shared.add(coder)
            defer { Task { @MainActor in _ = await AgentManager.shared.delete(id: coder.id) } }
            let plain = ChatSessionData(
                title: "Plain",
                selectedModel: "gemma-4-12b-it-4bit",
                turns: [ChatTurnData(role: .user, content: "hi")]
            )
            let harness = ChatSessionData(
                title: "Harness",
                turns: [ChatTurnData(role: .user, content: "fix it")],
                agentId: coder.id
            )
            for session in [plain, harness] { try db.saveSession(session) }

            let store = makeChatsRouteCLIAccessStore()
            let cli = [CLIAccessStore.headerName: store.mint(label: "chats")]
            let auth = try ChatsAPIRouteTests.ownerKey()
            let server = try await startChatsRouteTestServer(
                validator: .forAlice(),
                trustLoopback: true,
                cliAccessStore: store
            )
            defer { Task { await server.shutdown() } }

            let rows = try Self.chats(try await Self.get(server, "/chats", headers: cli).body).rows
            let plainRow = try #require(rows.first { $0["id"] as? String == plain.id.uuidString })
            #expect(plainRow["model"] as? String == "gemma-4-12b-it-4bit")
            #expect(plainRow["coder_model"] is NSNull)
            #expect(plainRow["effort"] is NSNull)
            // What a chat is doing now is for callers who may read it.
            #expect(plainRow["replying"] == nil && plainRow["reply_id"] == nil)
            let app = [LocalAPIKeyPolicy.appTokenHeaderName: LocalAPIKeyPolicy.appSessionToken]
            let appRow = try Self.chats(try await Self.get(server, "/chats", headers: app).body).rows.first
            #expect(appRow?["id"] != nil && appRow?["replying"] == nil && appRow?["reply_id"] == nil)
            try await ChatMessagesAPI.withAvailability(true) {
                for headers in [app, [CLIAccessStore.headerName: store.mint(label: "replying")]] {
                    let row = try Self.chats(try await Self.get(server, "/chats", headers: headers).body).rows.first
                    #expect(row?["id"] != nil && row?["replying"] == nil && row?["reply_id"] == nil)
                }
                let row = try Self.chats(try await Self.get(server, "/chats", headers: auth).body).rows.first
                #expect(row?["replying"] as? Bool == false && row?["reply_id"] is NSNull)
            }
            let harnessRow = try #require(rows.first { $0["id"] as? String == harness.id.uuidString })
            #expect(harnessRow["model"] is NSNull)
            #expect(harnessRow["coder_model"] as? String == "opus")
            #expect(harnessRow["effort"] as? String == "xhigh")
            for row in [plainRow, harnessRow] {
                #expect(row["waiting_messages"] as? Int == 0)
                #expect(row["running_subagents"] as? Int == 0)
            }

            for (session, model, coderModel) in [
                (plain, "gemma-4-12b-it-4bit" as String?, nil as String?), (harness, nil, "opus"),
            ] {
                let detail = try await Self.get(server, "/chats/\(session.id.uuidString)", headers: auth)
                #expect(detail.status == 200, "\(detail.body)")
                let object = try #require(JSONSerialization.jsonObject(with: Data(detail.body.utf8)) as? [String: Any])
                let chat = try #require(object["chat"] as? [String: Any])
                #expect(chat["model"] as? String == model)
                #expect(chat["coder_model"] as? String == coderModel)
                #expect(chat["waiting_messages"] as? Int == 0)
                #expect(chat["running_subagents"] as? Int == 0)
            }
        }
    }
}

// MARK: - Test server (shared with ChatsAPITests)

func makeChatsRouteCLIAccessStore() -> CLIAccessStore {
    CLIAccessStore(
        fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-access-\(UUID().uuidString).json")
    )
}

struct ChatsRouteTestServer {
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

func startChatsRouteTestServer(
    validator: APIKeyValidator,
    trustLoopback: Bool,
    cliAccessStore: CLIAccessStore = makeChatsRouteCLIAccessStore(),
    allowedOrigins: [String] = [],
    validatorProvider: (@Sendable () -> APIKeyValidator)? = nil
) async throws -> ChatsRouteTestServer {
    var config = ServerConfiguration.default
    config.allowedOrigins = allowedOrigins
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
                            apiKeyValidatorProvider: validatorProvider,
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
