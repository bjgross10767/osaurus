//
//  ModelsAPITests.swift
//  OsaurusCoreTests
//
//  The owner's model, coder and artifact routes (`ModelsAPI`) and
//  `osaurus_session_id` on `/agents/{id}/run` and `/dispatch`, end to end
//  over a real NIO server: an all-agents key works on the LAN and through a
//  reverse proxy on the Mac (forwarded headers change nothing), no key is
//  401, an agent-scoped key reads only its own agent's coder model, a browser origin
//  not in Allowed Origins is refused, and each route's own 400 and 404.
//

import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

@testable import OsaurusCore

@Suite(.serialized, .agentManagerStorage)
@MainActor
struct ModelsAPITests {

    // MARK: - Fixtures

    private struct Server {
        let group: MultiThreadedEventLoopGroup
        let channel: Channel
        let lease: HTTPServerTestLease
        let port: Int

        func shutdown() async {
            _ = try? await channel.close()
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                group.shutdownGracefully { _ in cont.resume() }
            }
            await lease.release()
        }
    }

    /// `trustLoopback: true` is a caller on this Mac (a reverse proxy such
    /// as Caddy forwarding to 127.0.0.1); `false` is a LAN caller, since the
    /// server stops trusting loopback when it is exposed to the network.
    private static func startServer(validator: APIKeyValidator, trustLoopback: Bool) async throws -> Server {
        var config = ServerConfiguration.default
        config.allowedOrigins = ["https://allowed.example"]
        let lease = await HTTPServerTestLock.shared.acquire()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let bootstrap = ServerBootstrap(group: group)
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
                                cliAccessStore: CLIAccessStore(
                                    fileURL: FileManager.default.temporaryDirectory
                                        .appendingPathComponent("cli-access-\(UUID().uuidString).json")
                                ),
                                cliAccessPrompter: CLIAccessPrompter { _, _, _ in .denied }
                            )
                        )
                    }
                }
            let channel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
            return Server(group: group, channel: channel, lease: lease, port: channel.localAddress?.port ?? 0)
        } catch {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                group.shutdownGracefully { _ in cont.resume() }
            }
            await lease.release()
            throw error
        }
    }

    /// Alice's master key (an all-agents key), and an agent-scoped key for a
    /// derived agent address, both valid for the validator.
    private struct Keys {
        let validator: APIKeyValidator
        let allAgents: String
        let scoped: String
        let scopedAddress: String
    }

    private static func keys() throws -> Keys {
        let agent = try AgentKey.deriveAddress(masterKey: TestKeys.alicePrivateKey, index: 7)
        let agentKey = AgentKey.derive(masterKey: TestKeys.alicePrivateKey, index: 7)
        let validator = APIKeyValidator(
            agentAddresses: [agent],
            masterAddress: TestKeys.aliceAddress,
            effectiveWhitelist: [TestKeys.aliceAddress.lowercased(), agent.lowercased()],
            revocationSnapshot: RevocationSnapshot(revokedKeys: [], counterThresholds: [:]),
            hasKeys: true
        )
        let master = try TokenBuilder.build(
            privateKey: TestKeys.alicePrivateKey,
            iss: TestKeys.aliceAddress,
            aud: TestKeys.aliceAddress
        )
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let scoped = try TokenBuilder.build(privateKey: agentKey, iss: agent, aud: agent, nonce: nonce)
        return Keys(validator: validator, allAgents: master, scoped: scoped, scopedAddress: agent)
    }

    private struct Answer {
        let status: Int
        let body: String
        let data: Data
        let contentType: String?
        /// Header names lowercased.
        let headers: [String: String]
    }

    private static func send(
        _ method: String,
        _ path: String,
        token: String? = nil,
        body: String? = nil,
        headers: [String: String] = [:],
        server: Server
    ) async throws -> Answer {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)\(path)")!)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        return Answer(
            status: http?.statusCode ?? -1,
            body: String(decoding: data, as: UTF8.self),
            data: data,
            contentType: http?.value(forHTTPHeaderField: "Content-Type"),
            headers: Dictionary(
                ((http?.allHeaderFields as? [String: String]) ?? [:]).map { ($0.key.lowercased(), $0.value) },
                uniquingKeysWith: { first, _ in first }
            )
        )
    }

    /// The headers Caddy adds when it forwards a phone's request.
    private static let forwarded = [
        "X-Forwarded-For": "192.168.1.44",
        "X-Forwarded-Host": "studio.example.lan:8446",
        "X-Forwarded-Proto": "https",
        "Via": "1.1 Caddy",
    ]

    private static let fixtureModel = "models-api-test/fixture-model"

    /// Puts a known row in the shared picker cache for `body`.
    @MainActor
    private static func withFixtureModel<T>(_ body: () async throws -> T) async rethrows -> T {
        let cache = ModelPickerItemCache.shared
        let previous = cache._setItemsForTesting(
            [ModelPickerItem(id: fixtureModel, displayName: "Fixture", source: .local)])
        defer { cache._setItemsForTesting(previous) }
        return try await body()
    }

    /// A Claude Code agent (on its own runtime whose config dir holds two
    /// skills), registered under the scoped key's address, for `body`.
    @MainActor
    private static func withCoderAgent<T>(
        address: String,
        _ body: (_ coder: Agent, _ plain: Agent) async throws -> T
    ) async throws -> T {
        let configDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("models-api-claude-\(UUID().uuidString.prefix(8))", isDirectory: true)
        for (folder, frontmatter) in [
            ("zeta", "---\nname: zeta-skill\ndescription: >\n  Last one,\n  folded.\n---\nbody"),
            ("alpha", "---\nname: alpha\ndescription: First skill\n---\nbody"),
        ] {
            let dir = configDir.appendingPathComponent("skills/\(folder)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(frontmatter.utf8).write(to: dir.appendingPathComponent("SKILL.md"))
        }
        let runtime = HarnessRuntime(
            name: "Claude Code Test",
            kind: .claudeCode,
            environment: ["CLAUDE_CONFIG_DIR": configDir.path]
        )
        HarnessRuntimeStore.shared.upsert(runtime)
        let coder = Agent(
            name: "Models API coder",
            claudeCode: ClaudeCodeAgentConfig(model: "opus", effort: "high"),
            runtime: .harness(runtime.id)
        )
        let plain = Agent(name: "Models API plain", autonomousExec: AutonomousExecConfig(enabled: false))
        AgentManager.shared.add(coder)
        AgentManager.shared.add(plain)
        AgentIdentityRegistry.shared.update(
            addresses: [address],
            indices: [7],
            addressByAgentId: [coder.id: address]
        )
        defer {
            AgentIdentityRegistry.shared.update(addresses: [], indices: [], addressByAgentId: [:])
            HarnessRuntimeStore.shared.remove(id: runtime.id)
            try? FileManager.default.removeItem(at: configDir)
        }
        let result = try await body(coder, plain)
        _ = await AgentManager.shared.delete(id: coder.id)
        _ = await AgentManager.shared.delete(id: plain.id)
        return result
    }

    // MARK: - Route matching

    @Test func sharedFilesAreAlwaysDownloads() {
        #expect(
            ModelsAPI.contentDisposition(filename: "report.txt")
                == #"attachment; filename="report.txt"; filename*=UTF-8''report.txt"#
        )
        let odd = ModelsAPI.contentDisposition(filename: "a\"b\u{e9}.png")
        #expect(odd.hasPrefix(#"attachment; filename="a_b_.png""#), "\(odd)")
    }

    @Test func routesMatchOnlyTheirMethodsAndShapes() {
        #expect(ModelsAPIRoute(method: .GET, path: "/models/picker") == .picker)
        #expect(ModelsAPIRoute(method: .POST, path: "/models/picker") == nil)
        #expect(ModelsAPIRoute(method: .POST, path: "/models/options") == .options(write: false))
        #expect(ModelsAPIRoute(method: .PUT, path: "/models/options") == .options(write: true))
        #expect(ModelsAPIRoute(method: .PUT, path: "/models/favorites") == .favorites)
        #expect(ModelsAPIRoute(method: .GET, path: "/models/favorites") == nil)
        #expect(
            ModelsAPIRoute(method: .GET, path: "/agents/abc/coder-model") == .coderModel(agent: "abc", write: false)
        )
        #expect(ModelsAPIRoute(method: .PUT, path: "/agents/abc/coder-model") == .coderModel(agent: "abc", write: true))
        #expect(ModelsAPIRoute(method: .GET, path: "/agents/abc/model") == .agentModel(agent: "abc", write: false))
        #expect(ModelsAPIRoute(method: .PUT, path: "/agents/abc/model") == .agentModel(agent: "abc", write: true))
        #expect(ModelsAPIRoute(method: .POST, path: "/agents/abc/model") == nil)
        #expect(ModelsAPIRoute(method: .GET, path: "/agents/abc/coder-skills") == .coderSkills(agent: "abc"))
        #expect(ModelsAPIRoute(method: .GET, path: "/agents/abc/tools") == .agentTools(agent: "abc"))
        #expect(ModelsAPIRoute(method: .GET, path: "/agents/abc/avatar") == .agentAvatar(agent: "abc"))
        #expect(ModelsAPIRoute(method: .PATCH, path: "/agents/abc/tools") == nil)
        #expect(ModelsAPIRoute(method: .GET, path: "/agents/abc") == nil)
        #expect(
            ModelsAPIRoute(method: .GET, path: "/artifacts/c/a%20b.txt")
                == .artifact(contextId: "c", filename: "a b.txt")
        )
        #expect(ModelsAPIRoute(method: .GET, path: "/artifacts/c") == nil)
        #expect(ModelsAPIRoute(method: .GET, path: "/models") == nil, "the open model list is untouched")
        #expect(!LocalAPIKeyPolicy.isOpenLocalRoute(method: .GET, path: "/models/picker"), "every route is locked")
        #expect(!LocalAPIKeyPolicy.isOpenLocalRoute(method: .POST, path: "/models/options"))
    }

    // MARK: - Credentials (every route)

    private static let everyRoute: [(method: String, path: String, body: String?)] = [
        ("GET", "/models/picker", nil),
        ("POST", "/models/options", #"{"model":"x"}"#),
        ("PUT", "/models/options", #"{"model":"x","option":"thinking","value":true}"#),
        ("PUT", "/models/favorites", #"{"key":"local:x","favorite":true}"#),
        ("GET", "/agents/\(UUID().uuidString)/coder-model", nil),
        ("PUT", "/agents/\(UUID().uuidString)/coder-model", #"{"model":"opus"}"#),
        ("GET", "/agents/\(UUID().uuidString)/model", nil),
        ("PUT", "/agents/\(UUID().uuidString)/model", #"{"runtime_id":null,"model":"x"}"#),
        ("GET", "/agents/\(UUID().uuidString)/coder-skills", nil),
        ("GET", "/agents/\(UUID().uuidString)/tools", nil),
        ("GET", "/agents/\(UUID().uuidString)/avatar", nil),
        ("GET", "/artifacts/\(UUID().uuidString)/x.txt", nil),
    ]

    @Test func everyRouteIs401WithoutAKey_onTheLANAndThroughAProxy() async throws {
        let keys = try Self.keys()
        for trustLoopback in [false, true] {
            let server = try await Self.startServer(validator: keys.validator, trustLoopback: trustLoopback)
            for route in Self.everyRoute {
                let answer = try await Self.send(
                    route.method,
                    route.path,
                    body: route.body,
                    headers: Self.forwarded,
                    server: server
                )
                #expect(answer.status == 401, "\(route.method) \(route.path) trust=\(trustLoopback): \(answer.body)")
            }
            await server.shutdown()
        }
    }

    @Test func everyRouteRefusesABrowserOriginNotListed() async throws {
        let keys = try Self.keys()
        let server = try await Self.startServer(validator: keys.validator, trustLoopback: true)
        for route in Self.everyRoute {
            let answer = try await Self.send(
                route.method,
                route.path,
                token: keys.allAgents,
                body: route.body,
                headers: ["Origin": "https://evil.example"],
                server: server
            )
            #expect(answer.status == 403, "\(route.method) \(route.path)")
            #expect(answer.body.contains("browser_origin_refused"), "\(route.method) \(route.path)")
        }
        // A listed origin passes the origin check (and reaches the route).
        let listed = try await Self.send(
            "GET",
            "/models/picker",
            token: keys.allAgents,
            headers: ["Origin": "https://allowed.example"],
            server: server
        )
        #expect(listed.status == 200, "\(listed.body)")
        await server.shutdown()
    }

    // MARK: - /models/picker

    @Test func picker_allAgentsKey_onTheLANAndForwardedThroughAProxy() async throws {
        let keys = try Self.keys()
        try await Self.withFixtureModel {
            for (trustLoopback, headers) in [(false, [:]), (true, Self.forwarded)] {
                let server = try await Self.startServer(validator: keys.validator, trustLoopback: trustLoopback)
                let answer = try await Self.send(
                    "GET",
                    "/v1/models/picker",
                    token: keys.allAgents,
                    headers: headers,
                    server: server
                )
                await server.shutdown()
                #expect(answer.status == 200, "trust=\(trustLoopback): \(answer.body)")
                let json = try #require(try JSONSerialization.jsonObject(with: answer.data) as? [String: Any])
                #expect(json["favorites"] is [String])
                let models = try #require(json["models"] as? [[String: Any]])
                let row = try #require(models.first { $0["id"] as? String == Self.fixtureModel })
                #expect(row["name"] as? String == "Fixture")
                #expect(row["source"] as? String == "local")
                #expect(row["tab"] as? String != nil && row["tab_title"] as? String != nil)
                #expect(row["kind"] as? String == "chat")
            }
        }
    }

    @Test func modelsRoutes_scopedKey_isOwnerOnly() async throws {
        let keys = try Self.keys()
        for trustLoopback in [false, true] {
            let server = try await Self.startServer(validator: keys.validator, trustLoopback: trustLoopback)
            for route in Self.everyRoute where route.path.hasPrefix("/models/") {
                let answer = try await Self.send(
                    route.method,
                    route.path,
                    token: keys.scoped,
                    body: route.body,
                    server: server
                )
                #expect(answer.status == 403, "\(route.method) \(route.path): \(answer.body)")
                #expect(answer.body.contains("owner_only"), "\(route.method) \(route.path): \(answer.body)")
            }
            await server.shutdown()
        }
    }

    // MARK: - /models/options

    @Test func options_readsTheModelsOptions_andRefusesBadBodiesAndUnknownModels() async throws {
        let keys = try Self.keys()
        try await Self.withFixtureModel {
            let server = try await Self.startServer(validator: keys.validator, trustLoopback: false)
            let ok = try await Self.send(
                "POST",
                "/models/options",
                token: keys.allAgents,
                body: #"{"model":"\#(Self.fixtureModel)"}"#,
                server: server
            )
            let empty = try await Self.send(
                "POST",
                "/models/options",
                token: keys.allAgents,
                body: "{}",
                server: server
            )
            let notJSON = try await Self.send(
                "POST",
                "/models/options",
                token: keys.allAgents,
                body: "model=x",
                server: server
            )
            let unknown = try await Self.send(
                "POST",
                "/models/options",
                token: keys.allAgents,
                body: #"{"model":"no/such-model"}"#,
                server: server
            )
            await server.shutdown()

            #expect(ok.status == 200, "\(ok.body)")
            let json = try #require(try JSONSerialization.jsonObject(with: ok.data) as? [String: Any])
            #expect(json["model"] as? String == Self.fixtureModel)
            #expect(json["options"] is [Any])
            #expect(empty.status == 400 && empty.body.contains("invalid_request"), "\(empty.body)")
            #expect(notJSON.status == 400, "\(notJSON.body)")
            #expect(unknown.status == 404 && unknown.body.contains("model_not_found"), "\(unknown.body)")
        }
    }

    @Test func optionsWrite_throughTheProxy_refusesBadBodiesUnknownOptionsAndUnknownModels() async throws {
        let keys = try Self.keys()
        try await Self.withFixtureModel {
            let server = try await Self.startServer(validator: keys.validator, trustLoopback: true)
            func put(_ body: String) async throws -> Answer {
                try await Self.send(
                    "PUT",
                    "/models/options",
                    token: keys.allAgents,
                    body: body,
                    headers: Self.forwarded,
                    server: server
                )
            }
            let noOption = try await put(#"{"model":"\#(Self.fixtureModel)"}"#)
            let badValue = try await put(#"{"model":"\#(Self.fixtureModel)","option":"thinking","value":[1]}"#)
            let unknownOption = try await put(#"{"model":"\#(Self.fixtureModel)","option":"noSuchOption","value":"x"}"#)
            let unknownModel = try await put(#"{"model":"no/such-model","option":"thinking","value":true}"#)
            await server.shutdown()

            #expect(noOption.status == 400 && noOption.body.contains("invalid_request"), "\(noOption.body)")
            #expect(badValue.status == 400, "\(badValue.body)")
            #expect(
                unknownOption.status == 404 && unknownOption.body.contains("unknown_option"),
                "\(unknownOption.body)"
            )
            #expect(unknownModel.status == 404 && unknownModel.body.contains("model_not_found"), "\(unknownModel.body)")
        }
    }

    /// A write over plain HTTP from the LAN takes the owner-channel rule of
    /// every owner route that changes something, and so do continuing a chat
    /// and reading a task (its chat id). The Secure Channel side is in
    /// `SecureChannelE2ETests`.
    @Test func modelsWrites_overPlainLAN_needTheSecureChannel() async throws {
        let keys = try Self.keys()
        let server = try await Self.startServer(validator: keys.validator, trustLoopback: false)
        let options = try await Self.send(
            "PUT",
            "/models/options",
            token: keys.allAgents,
            body: #"{"model":"x","option":"thinking","value":true}"#,
            server: server
        )
        let favorites = try await Self.send(
            "PUT",
            "/models/favorites",
            token: keys.allAgents,
            body: #"{"key":"local:x","favorite":true}"#,
            server: server
        )
        let dispatch = try await Self.send(
            "POST",
            "/agents/\(UUID().uuidString)/dispatch",
            token: keys.allAgents,
            body: #"{"prompt":"hi","osaurus_session_id":"\#(UUID().uuidString)"}"#,
            server: server
        )
        let run = try await Self.send(
            "POST",
            "/agents/\(UUID().uuidString)/run",
            token: keys.allAgents,
            body: #"{"messages":[{"role":"user","content":"hi"}],"osaurus_session_id":"\#(UUID().uuidString)"}"#,
            server: server
        )
        let task = try await Self.send("GET", "/tasks/\(UUID().uuidString)", token: keys.allAgents, server: server)
        await server.shutdown()
        #expect(options.status == 426 && options.body.contains("secure_channel_required"), "\(options.body)")
        for answer in [dispatch, run, task] {
            #expect(answer.status == 426 && answer.body.contains("secure_channel_required"), "\(answer.body)")
        }
        #expect(favorites.status == 426 && favorites.body.contains("secure_channel_required"), "\(favorites.body)")
    }

    // MARK: - /models/favorites

    @Test func favorites_addsAndRemoves_andRefusesBadOrUnknownKeys() async throws {
        let keys = try Self.keys()
        let key = ModelPickerItem(id: Self.fixtureModel, displayName: "Fixture", source: .local).favoriteKey
        let stale = "local:models-api-test-gone-\(UUID().uuidString)"
        try await Self.withFixtureModel {
            FavoriteModelsStore.shared.add(stale)
            let server = try await Self.startServer(validator: keys.validator, trustLoopback: true)
            func put(_ body: String) async throws -> Answer {
                try await Self.send(
                    "PUT",
                    "/models/favorites",
                    token: keys.allAgents,
                    body: body,
                    headers: Self.forwarded,
                    server: server
                )
            }
            // The key holds a control character, so it goes through the encoder.
            func body(_ key: String, _ favorite: Bool) throws -> String {
                String(
                    decoding: try JSONSerialization.data(withJSONObject: ["key": key, "favorite": favorite]),
                    as: UTF8.self
                )
            }
            let added = try await put(try body(key, true))
            let removed = try await put(try body(key, false))
            let bad = try await put(#"{"key":""}"#)
            let unknown = try await put(#"{"key":"local:no-such-model","favorite":true}"#)
            let tooLong = try await put(
                #"{"key":"\#(String(repeating: "k", count: ModelsAPI.maxFavoriteKeyLength + 1))","favorite":false}"#
            )
            let staleRemoved = try await put(#"{"key":"\#(stale)","favorite":false}"#)
            await server.shutdown()

            #expect(added.status == 200, "\(added.body)")
            #expect(added.body.contains(Self.fixtureModel))
            #expect(removed.status == 200, "\(removed.body)")
            #expect(!removed.body.contains(Self.fixtureModel))
            #expect(bad.status == 400 && bad.body.contains("invalid_request"), "\(bad.body)")
            #expect(unknown.status == 400 && unknown.body.contains("unknown_favorite_key"), "\(unknown.body)")
            #expect(tooLong.status == 400 && tooLong.body.contains("invalid_request"), "\(tooLong.body)")
            // A stored key no picker row shows any more can still be cleared.
            #expect(staleRemoved.status == 200, "\(staleRemoved.body)")
            #expect(!FavoriteModelsStore.shared.favoriteKeys.contains(key))
            #expect(!FavoriteModelsStore.shared.favoriteKeys.contains(stale))
        }
    }

    // MARK: - /agents/{id}/coder-model, /agents/{id}/coder-skills

    @Test func coderModel_readsAndSets_throughTheProxy() async throws {
        let keys = try Self.keys()
        try await Self.withCoderAgent(address: keys.scopedAddress) { coder, plain in
            let server = try await Self.startServer(validator: keys.validator, trustLoopback: true)
            let path = "/agents/\(coder.id.uuidString)/coder-model"
            let read = try await Self.send("GET", path, token: keys.allAgents, headers: Self.forwarded, server: server)
            let set = try await Self.send(
                "PUT",
                path,
                token: keys.allAgents,
                body: #"{"model":"haiku"}"#,
                headers: Self.forwarded,
                server: server
            )
            let badModel = try await Self.send(
                "PUT",
                path,
                token: keys.allAgents,
                body: #"{"model":"gpt-6"}"#,
                server: server
            )
            let badBody = try await Self.send("PUT", path, token: keys.allAgents, body: #"{"mdl":1}"#, server: server)
            let notCoder = try await Self.send(
                "GET",
                "/agents/\(plain.id.uuidString)/coder-model",
                token: keys.allAgents,
                server: server
            )
            let unknown = try await Self.send(
                "GET",
                "/agents/\(UUID().uuidString)/coder-model",
                token: keys.allAgents,
                server: server
            )
            let badId = try await Self.send(
                "GET",
                "/agents/not-an-agent/coder-model",
                token: keys.allAgents,
                server: server
            )
            await server.shutdown()

            #expect(read.status == 200, "\(read.body)")
            let json = try #require(try JSONSerialization.jsonObject(with: read.data) as? [String: Any])
            #expect(json["agent_id"] as? String == coder.id.uuidString)
            #expect(json["model"] as? String == "opus")
            #expect(json["label"] as? String == "Opus")
            #expect(json["effort"] as? String == "high")
            #expect((json["runtime"] as? [String: Any])?["name"] as? String == "Claude Code Test")
            let choices = try #require(json["choices"] as? [[String: Any]])
            #expect(choices.compactMap { $0["id"] as? String } == ["sonnet", "opus", "fable", "haiku"])

            #expect(set.status == 200, "\(set.body)")
            #expect(set.body.contains(#""model":"haiku""#))
            #expect(
                await MainActor.run { AgentManager.shared.effectiveClaudeCodeConfig(for: coder.id).model } == "haiku"
            )
            #expect(badModel.status == 400 && badModel.body.contains("invalid_model"), "\(badModel.body)")
            #expect(badBody.status == 400 && badBody.body.contains("invalid_request"), "\(badBody.body)")
            #expect(notCoder.status == 404 && notCoder.body.contains("not_claude_code_agent"), "\(notCoder.body)")
            #expect(unknown.status == 404 && unknown.body.contains("agent_not_found"), "\(unknown.body)")
            #expect(badId.status == 400 && badId.body.contains("invalid_agent_id"), "\(badId.body)")
        }
    }

    @Test func coderSkills_listsTheRuntimesSkillsByName() async throws {
        let keys = try Self.keys()
        try await Self.withCoderAgent(address: keys.scopedAddress) { coder, plain in
            let server = try await Self.startServer(validator: keys.validator, trustLoopback: true)
            let answer = try await Self.send(
                "GET",
                "/agents/\(coder.id.uuidString)/coder-skills",
                token: keys.allAgents,
                headers: Self.forwarded,
                server: server
            )
            let notCoder = try await Self.send(
                "GET",
                "/agents/\(plain.id.uuidString)/coder-skills",
                token: keys.allAgents,
                server: server
            )
            await server.shutdown()

            #expect(answer.status == 200, "\(answer.body)")
            let json = try #require(try JSONSerialization.jsonObject(with: answer.data) as? [String: Any])
            let skills = try #require(json["skills"] as? [[String: String]])
            #expect(skills.map { $0["name"] } == ["alpha", "zeta-skill"])
            #expect(skills.first?["description"] == "First skill")
            #expect(skills.last?["description"]?.contains("Last one") == true)
            #expect(notCoder.status == 404 && notCoder.body.contains("not_claude_code_agent"), "\(notCoder.body)")
        }
    }

    @Test func coderRoutes_scopedKey_readsItsOwnModelOnly() async throws {
        let keys = try Self.keys()
        try await Self.withCoderAgent(address: keys.scopedAddress) { coder, plain in
            let server = try await Self.startServer(validator: keys.validator, trustLoopback: true)
            let own = try await Self.send(
                "GET",
                "/agents/\(coder.id.uuidString)/coder-model",
                token: keys.scoped,
                server: server
            )
            let ownSkills = try await Self.send(
                "GET",
                "/agents/\(coder.id.uuidString)/coder-skills",
                token: keys.scoped,
                server: server
            )
            let other = try await Self.send(
                "GET",
                "/agents/\(plain.id.uuidString)/coder-model",
                token: keys.scoped,
                server: server
            )
            let builtIn = try await Self.send(
                "GET",
                "/agents/\(Agent.defaultId.uuidString)/coder-skills",
                token: keys.scoped,
                server: server
            )
            let set = try await Self.send(
                "PUT",
                "/agents/\(coder.id.uuidString)/coder-model",
                token: keys.scoped,
                body: #"{"model":"haiku"}"#,
                server: server
            )
            await server.shutdown()

            #expect(own.status == 200, "\(own.body)")
            // Skills are the owner's: they list the whole runtime's config.
            #expect(ownSkills.status == 403 && ownSkills.body.contains("owner_only"), "\(ownSkills.body)")
            #expect(other.status == 403 && other.body.contains("agent_scope_denied"), "\(other.body)")
            #expect(builtIn.status == 403, "\(builtIn.body)")
            #expect(set.status == 403 && set.body.contains("owner_only"), "\(set.body)")
        }
    }

    // MARK: - /agents/{id}/model (`AgentModelAPITests` has the rest)

    @Test func agentModel_isTheOwnersOnly_andMovesAnAgentBothWays() async throws {
        let keys = try Self.keys()
        // No test runs the real CLI; checks may outlive this one.
        HarnessRuntimeAvailability.shared.check = { _ in .ready }
        try await Self.withCoderAgent(address: keys.scopedAddress) { coder, plain in
            let (path, plainPath) = ("/agents/\(coder.id.uuidString)/model", "/agents/\(plain.id.uuidString)/model")
            let runtime = try #require(coder.runtime?.harnessId?.uuidString)
            let alias = #"{"runtime_id":"\#(runtime)","model":"haiku"}"#
            let leave = #"{"runtime_id":null,"model":"\#(Self.fixtureModel)"}"#
            let enter = #"{"runtime_id":"\#(runtime)","model":"opus"}"#
            try await Self.withFixtureModel {
                let server = try await Self.startServer(validator: keys.validator, trustLoopback: true)
                func call(_ method: String, _ path: String, _ token: String?, _ body: String? = nil) async throws
                    -> Answer
                {
                    // Without a key: this Mac's own app.
                    let app = [LocalAPIKeyPolicy.appTokenHeaderName: LocalAPIKeyPolicy.appSessionToken]
                    let headers = token == nil ? app : await Self.forwarded
                    return try await Self.send(method, path, token: token, body: body, headers: headers, server: server)
                }
                let ownRead = try await call("GET", path, keys.scoped)
                let ownWrite = try await call("PUT", path, keys.scoped, alias)
                #expect(ownRead.status == 403 && ownRead.body.contains("owner_only"), "\(ownRead.body)")
                #expect(ownWrite.status == 403 && ownWrite.body.contains("owner_only"), "\(ownWrite.body)")
                #expect(AgentManager.shared.effectiveClaudeCodeConfig(for: coder.id).model == "opus")

                for token in [keys.allAgents, nil] {
                    for (path, body, runs) in [(path, leave, nil), (plainPath, enter, runtime), (path, enter, runtime)]
                    {
                        let answer = try await call("PUT", path, token, body)
                        let json = try JSONSerialization.jsonObject(with: answer.data) as? [String: Any]
                        #expect(answer.status == 200 && json?["runtime_id"] as? String == runs, "\(answer.body)")
                    }
                    #expect(AgentManager.shared.effectiveRuntime(for: plain.id).harnessId?.uuidString == runtime)
                    AgentManager.shared.updateRuntime(.builtIn, for: plain.id)
                    let builtIn = try await call("GET", "/agents/default/model", token)
                    #expect(builtIn.status == 403, "\(builtIn.body)")
                    #expect(builtIn.body.contains("built_in_agent_not_exposable"), "\(builtIn.body)")
                }
                #expect(AgentManager.shared.effectiveRuntime(for: coder.id).harnessId?.uuidString == runtime)

                let set = try await call("PUT", "/v1" + path, keys.allAgents, alias)
                #expect(set.status == 200 && set.body.contains(#""model":"haiku""#), "\(set.body)")
                let read = try await call("GET", path, keys.allAgents)
                #expect(read.status == 200 && read.body.contains(#""model":"haiku""#), "\(read.body)")
                await server.shutdown()

                let lan = try await Self.startServer(validator: keys.validator, trustLoopback: false)
                // The general gate for `/agents/…` misses the second form; the route's own rule doesn't.
                for path in [path, "/" + path] {
                    for (method, body) in [("GET", nil), ("PUT", alias)] {
                        let answer = try await Self.send(method, path, token: keys.allAgents, body: body, server: lan)
                        #expect(
                            answer.status == 426 && answer.body.contains("secure_channel_required"),
                            "\(method) \(path): \(answer.body)"
                        )
                    }
                }
                await lan.shutdown()
            }
        }
    }

    /// `/agents/*` is a Secure-Channel route for a remote all-agents key,
    /// as every other `/agents` route.
    @Test func coderModel_overPlainLAN_needsTheSecureChannel() async throws {
        let keys = try Self.keys()
        let server = try await Self.startServer(validator: keys.validator, trustLoopback: false)
        let answer = try await Self.send(
            "GET",
            "/agents/\(UUID().uuidString)/coder-model",
            token: keys.allAgents,
            server: server
        )
        await server.shutdown()
        #expect(answer.status == 426 && answer.body.contains("secure_channel_required"), "\(answer.body)")
    }

    // MARK: - /agents/{id}/tools, /agents/{id}/avatar

    /// The tool catalog and avatar Sync sends the iPhone, for the owner's
    /// all-agents key through the proxy; owner-only (an agent-scoped key is
    /// refused even for its own agent), and Secure Channel only from
    /// another machine.
    @Test func agentToolsAndAvatar_serveSyncsAnswerToTheOwnerOnly() async throws {
        let keys = try Self.keys()
        try await Self.withCoderAgent(address: keys.scopedAddress) { coder, plain in
            let avatars = OsaurusPaths.agents().appendingPathComponent("avatars", isDirectory: true)
            try FileManager.default.createDirectory(at: avatars, withIntermediateDirectories: true)
            let filename = "models-api-\(UUID().uuidString).png"
            let image = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            try image.write(to: avatars.appendingPathComponent(filename))
            let pictured = Agent(name: "Models API avatar", customAvatarFilename: filename)
            AgentManager.shared.add(pictured)
            AvatarExistenceCache.shared.invalidateAll()
            defer { try? FileManager.default.removeItem(at: avatars.appendingPathComponent(filename)) }

            let proxy = try await Self.startServer(validator: keys.validator, trustLoopback: true)
            func get(_ path: String, _ token: String) async throws -> Answer {
                try await Self.send("GET", path, token: token, headers: Self.forwarded, server: proxy)
            }
            let tools = try await get("/agents/\(coder.id.uuidString)/tools", keys.allAgents)
            let avatar = try await get("/agents/\(pictured.id.uuidString)/avatar", keys.allAgents)
            let noAvatar = try await get("/agents/\(plain.id.uuidString)/avatar", keys.allAgents)
            let unknown = try await get("/agents/\(UUID().uuidString)/tools", keys.allAgents)
            let scopedTools = try await get("/agents/\(coder.id.uuidString)/tools", keys.scoped)
            let scopedAvatar = try await get("/agents/\(coder.id.uuidString)/avatar", keys.scoped)
            let expected = ToolRegistry.shared.listTools().map { HTTPHandler.agentToolDTO(for: $0, agent: coder) }
            await proxy.shutdown()
            _ = await AgentManager.shared.delete(id: pictured.id)
            let lan = try await Self.startServer(validator: keys.validator, trustLoopback: false)
            let plainTools = try await Self.send(
                "GET",
                "/agents/\(coder.id.uuidString)/tools",
                token: keys.allAgents,
                server: lan
            )
            let plainAvatar = try await Self.send(
                "GET",
                "/agents/\(coder.id.uuidString)/avatar",
                token: keys.allAgents,
                server: lan
            )
            await lan.shutdown()

            #expect(tools.status == 200, "\(tools.body)")
            let json = try #require(try JSONSerialization.jsonObject(with: tools.data) as? [String: Any])
            let rows = try #require(json["tools"] as? [[String: Any]])
            #expect(rows.map { $0["name"] as? String } == expected.map(\.name))
            if let row = rows.first, let want = expected.first {
                #expect(row["policy"] as? String == want.policy)
                #expect(row["agent_enabled"] as? Bool == want.agent_enabled)
                #expect(row["remote_safe"] as? Bool == want.remote_safe)
                #expect(row["built_in"] as? Bool == want.built_in)
            }
            #expect(avatar.status == 200, "\(avatar.body)")
            #expect(avatar.data == image)
            #expect(avatar.contentType == "image/png", "\(avatar.contentType ?? "nil")")
            #expect(avatar.headers["x-content-type-options"] == "nosniff")
            #expect(noAvatar.status == 404 && noAvatar.body.contains("no_custom_avatar"), "\(noAvatar.body)")
            #expect(unknown.status == 404 && unknown.body.contains("agent_not_found"), "\(unknown.body)")
            #expect(scopedTools.status == 403 && scopedTools.body.contains("owner_only"), "\(scopedTools.body)")
            #expect(scopedAvatar.status == 403 && scopedAvatar.body.contains("owner_only"), "\(scopedAvatar.body)")
            #expect(
                plainTools.status == 426 && plainTools.body.contains("secure_channel_required"),
                "\(plainTools.body)"
            )
            #expect(
                plainAvatar.status == 426 && plainAvatar.body.contains("secure_channel_required"),
                "\(plainAvatar.body)"
            )
        }
    }

    // MARK: - /artifacts

    @Test func artifacts_serveTheSharedFileToTheOwnerOnly() async throws {
        let keys = try Self.keys()
        try await Self.withCoderAgent(address: keys.scopedAddress) { coder, plain in
            let ownContext = UUID()
            let otherContext = UUID()
            await MainActor.run {
                ChatSessionsManager.shared.applyRemote([
                    ChatSessionData(
                        id: ownContext,
                        title: "own",
                        createdAt: Date(),
                        updatedAt: Date(),
                        turns: [],
                        agentId: coder.id
                    ),
                    ChatSessionData(
                        id: otherContext,
                        title: "other",
                        createdAt: Date(),
                        updatedAt: Date(),
                        turns: [],
                        agentId: plain.id
                    ),
                ])
            }
            for context in [ownContext, otherContext] {
                let dir = OsaurusPaths.contextArtifactsDir(contextId: context.uuidString)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data("report \(context)".utf8).write(to: dir.appendingPathComponent("report.txt"))
            }
            defer {
                for context in [ownContext, otherContext] {
                    try? FileManager.default.removeItem(
                        at: OsaurusPaths.contextArtifactsDir(contextId: context.uuidString)
                    )
                }
            }
            let proxy = try await Self.startServer(validator: keys.validator, trustLoopback: true)
            let owner = try await Self.send(
                "GET",
                "/artifacts/\(otherContext.uuidString)/report.txt",
                token: keys.allAgents,
                headers: Self.forwarded,
                server: proxy
            )
            let missing = try await Self.send(
                "GET",
                "/artifacts/\(otherContext.uuidString)/nope.txt",
                token: keys.allAgents,
                server: proxy
            )
            let escape = try await Self.send(
                "GET",
                "/artifacts/\(otherContext.uuidString)/..%2F..%2Fconfig.json",
                token: keys.allAgents,
                server: proxy
            )
            let scopedOwn = try await Self.send(
                "GET",
                "/artifacts/\(ownContext.uuidString)/report.txt",
                token: keys.scoped,
                server: proxy
            )
            let scopedOther = try await Self.send(
                "GET",
                "/artifacts/\(otherContext.uuidString)/report.txt",
                token: keys.scoped,
                server: proxy
            )
            await proxy.shutdown()
            let lan = try await Self.startServer(validator: keys.validator, trustLoopback: false)
            let plaintext = try await Self.send(
                "GET",
                "/artifacts/\(otherContext.uuidString)/report.txt",
                token: keys.allAgents,
                server: lan
            )
            await lan.shutdown()

            #expect(owner.status == 200, "\(owner.body)")
            #expect(owner.body == "report \(otherContext)")
            #expect(owner.contentType?.hasPrefix("text/plain") == true, "\(owner.contentType ?? "nil")")
            #expect(owner.headers["x-content-type-options"] == "nosniff")
            #expect(owner.headers["content-disposition"]?.hasPrefix(#"attachment; filename="report.txt""#) == true)
            #expect(missing.status == 404 && missing.body.contains("artifact_not_found"), "\(missing.body)")
            #expect(escape.status == 404, "\(escape.body)")
            #expect(scopedOwn.status == 403 && scopedOwn.body.contains("owner_only"), "\(scopedOwn.body)")
            #expect(scopedOther.status == 403 && scopedOther.body.contains("owner_only"), "\(scopedOther.body)")
            #expect(plaintext.status == 426 && plaintext.body.contains("secure_channel_required"), "\(plaintext.body)")
        }
    }

    // MARK: - osaurus_session_id on /run and /dispatch

    @Test func runAndDispatch_osaurusSessionId_refusalsOverHTTP() async throws {
        let keys = try Self.keys()
        try await Self.withCoderAgent(address: keys.scopedAddress) { coder, plain in
            let chat = UUID()
            let otherAgentsChat = UUID()
            await MainActor.run {
                ChatSessionsManager.shared.applyRemote([
                    ChatSessionData(
                        id: chat,
                        title: "plain chat",
                        createdAt: Date(),
                        updatedAt: Date(),
                        turns: [],
                        agentId: plain.id
                    ),
                    ChatSessionData(
                        id: otherAgentsChat,
                        title: "coder chat",
                        createdAt: Date(),
                        updatedAt: Date(),
                        turns: [],
                        agentId: coder.id
                    ),
                ])
            }
            let server = try await Self.startServer(validator: keys.validator, trustLoopback: true)
            func run(_ agent: UUID, _ session: String, token: String) async throws -> Answer {
                try await Self.send(
                    "POST",
                    "/agents/\(agent.uuidString)/run",
                    token: token,
                    body:
                        #"{"messages":[{"role":"user","content":"hi"}],"stream":true,"osaurus_session_id":"\#(session)"}"#,
                    headers: Self.forwarded,
                    server: server
                )
            }
            // The scoped key's own agent is `coder`.
            let scopedRun = try await run(coder.id, otherAgentsChat.uuidString, token: keys.scoped)
            let scopedDispatch = try await Self.send(
                "POST",
                "/agents/\(coder.id.uuidString)/dispatch",
                token: keys.scoped,
                body: #"{"prompt":"status","osaurus_session_id":"\#(otherAgentsChat.uuidString)"}"#,
                server: server
            )
            let malformed = try await run(plain.id, "not-a-uuid", token: keys.allAgents)
            let unknown = try await run(plain.id, UUID().uuidString, token: keys.allAgents)
            // Only a paired phone's key may start a chat under a new id.
            let unpairedCreate = try await Self.send(
                "POST",
                "/agents/\(plain.id.uuidString)/run",
                token: keys.allAgents,
                body:
                    #"{"messages":[{"role":"user","content":"hi"}],"stream":true,"osaurus_session_id":"\#(UUID().uuidString)","osaurus_create_session":true}"#,
                headers: Self.forwarded,
                server: server
            )
            let mismatch = try await run(plain.id, otherAgentsChat.uuidString, token: keys.allAgents)
            let continued = try await run(plain.id, chat.uuidString, token: keys.allAgents)
            let unknownDispatch = try await Self.send(
                "POST",
                "/agents/\(plain.id.uuidString)/dispatch",
                token: keys.allAgents,
                body: #"{"prompt":"status","osaurus_session_id":"\#(UUID().uuidString)"}"#,
                server: server
            )
            await server.shutdown()

            // `/run` ignores a non-owner's chat id, as it always has: no refusal,
            // and no continuation (the run goes on to a model this host lacks).
            #expect(!scopedRun.body.contains("owner_only"), "\(scopedRun.body)")
            #expect(!scopedRun.body.contains("session_"), "\(scopedRun.body)")
            #expect(
                scopedDispatch.status == 403 && scopedDispatch.body.contains("owner_only"),
                "\(scopedDispatch.body)"
            )
            #expect(malformed.status == 400 && malformed.body.contains("invalid_request"), "\(malformed.body)")
            // Refusals that need the chat store arrive in band, with a code.
            #expect(unknown.body.contains(#""code":"session_not_found""#), "\(unknown.body)")
            #expect(unpairedCreate.body.contains(#""code":"session_not_found""#), "\(unpairedCreate.body)")
            #expect(mismatch.body.contains(#""code":"session_agent_mismatch""#), "\(mismatch.body)")
            // The owner's own chat passes the check (the run then goes on to
            // its model, which this test host doesn't have).
            #expect(!continued.body.contains("session_"), "\(continued.body)")
            #expect(
                unknownDispatch.status == 404 && unknownDispatch.body.contains("session_not_found"),
                "\(unknownDispatch.body)"
            )
        }
    }

    @Test func dispatch_answersWithTheChatId() async throws {
        let keys = try Self.keys()
        try await Self.withCoderAgent(address: keys.scopedAddress) { _, plain in
            let server = try await Self.startServer(validator: keys.validator, trustLoopback: true)
            let answer = try await Self.send(
                "POST",
                "/agents/\(plain.id.uuidString)/dispatch",
                token: keys.allAgents,
                body: #"{"prompt":"status"}"#,
                headers: Self.forwarded,
                server: server
            )
            await server.shutdown()
            #expect(answer.status == 202, "\(answer.body)")
            let json = try #require(try JSONSerialization.jsonObject(with: answer.data) as? [String: Any])
            let id = try #require(json["id"] as? String)
            #expect(json["osaurus_session_id"] as? String == id)
            if let taskId = UUID(uuidString: id) {
                await MainActor.run {
                    BackgroundTaskManager.shared.cancelTask(taskId)
                    BackgroundTaskManager.shared.finalizeTask(taskId)
                }
            }
        }
    }
}

/// `DispatchSessionContinuation.runRefusal`: the checks `/run` shares with
/// the dispatch route.
@Suite(.serialized)
@MainActor
struct AgentRunContinuationTests {
    private func chat(agentId: UUID?) -> ChatSessionData {
        let chat = ChatSessionData(
            id: UUID(),
            title: "run continuation",
            createdAt: Date(),
            updatedAt: Date(),
            turns: [],
            agentId: agentId
        )
        ChatSessionsManager.shared.applyRemote([chat])
        return chat
    }

    @Test func anOwnersChatForTheSameAgentIsContinued() {
        let agentId = UUID()
        let chat = chat(agentId: agentId)
        #expect(
            DispatchSessionContinuation.runRefusal(
                sessionId: chat.id,
                agentId: agentId,
                callerOwnsThisMac: true,
                startsChat: false
            ) == nil
        )
        let defaults = self.chat(agentId: nil)
        #expect(
            DispatchSessionContinuation.runRefusal(
                sessionId: defaults.id,
                agentId: Agent.defaultId,
                callerOwnsThisMac: true,
                startsChat: false
            ) == nil,
            "a chat with no agent is the Default agent's"
        )
    }

    @Test func unknownMismatchedNonOwnerAndBusyAreRefused() {
        let agentId = UUID()
        let chat = chat(agentId: agentId)
        #expect(
            DispatchSessionContinuation.runRefusal(
                sessionId: chat.id,
                agentId: agentId,
                callerOwnsThisMac: false,
                startsChat: false
            ) == .ownerOnly
        )
        #expect(
            DispatchSessionContinuation.runRefusal(
                sessionId: UUID(),
                agentId: agentId,
                callerOwnsThisMac: true,
                startsChat: false
            ) == .sessionNotFound
        )
        #expect(
            DispatchSessionContinuation.runRefusal(
                sessionId: UUID(),
                agentId: agentId,
                callerOwnsThisMac: true,
                startsChat: true
            ) == nil,
            "a paired phone's osaurus_create_session starts the chat an unknown id names"
        )
        #expect(
            DispatchSessionContinuation.runRefusal(
                sessionId: chat.id,
                agentId: UUID(),
                callerOwnsThisMac: true,
                startsChat: false
            ) == .agentMismatch
        )

        let manager = BackgroundTaskManager.makeForTesting()
        let context = ExecutionContext(agentId: agentId)
        let state = BackgroundTaskState(
            id: chat.id,
            taskTitle: "running",
            agentId: agentId,
            chatSession: context.chatSession,
            executionContext: context,
            showToast: false
        )
        manager.registerTaskForTesting(state)
        defer { manager.finalizeTask(state.id) }
        let busy = DispatchSessionContinuation.runRefusal(
            sessionId: chat.id,
            agentId: agentId,
            callerOwnsThisMac: true,
            startsChat: false,
            manager: manager
        )
        #expect(busy == .busy)
        #expect(DispatchSessionContinuation.streamErrorMessage(.busy).hasPrefix("session_busy: "))
    }
}
