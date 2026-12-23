//
//  OwnerApprovalsAPITests.swift
//  OsaurusCoreTests
//
//  `GET /approvals` and `POST /approvals/{id}` for the owner, end to end over
//  a real NIO server: an all-agents key through a reverse proxy on the Mac
//  lists every card on the approval panel (a Mac chat's included) and
//  answers it through the panel's own resolution, so the waiting run and the
//  attention item settle, recorded as the `api` surface with the key and
//  transport that answered. `always_allow` needs `"confirm": true`, and
//  `arguments` is capped. The terminal path keeps its own rules; a CLI
//  token, the app token, a harness agent token, an agent-scoped key, a
//  browser origin, a relayed caller and a remote plaintext caller are
//  refused.
//

import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct OwnerApprovalsAPITests {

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
    /// as Caddy forwarding to 127.0.0.1); `false` is a LAN caller.
    private static func startServer(
        validator: APIKeyValidator,
        trustLoopback: Bool,
        cliAccessStore: CLIAccessStore
    ) async throws -> Server {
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
                                cliAccessStore: cliAccessStore,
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

    private struct Keys {
        let validator: APIKeyValidator
        let allAgents: String
        let scoped: String
    }

    private static func keys() throws -> Keys {
        let agent = try AgentKey.deriveAddress(masterKey: TestKeys.alicePrivateKey, index: 9)
        let agentKey = AgentKey.derive(masterKey: TestKeys.alicePrivateKey, index: 9)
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
        return Keys(validator: validator, allAgents: master, scoped: scoped)
    }

    private static func cliStore() -> CLIAccessStore {
        CLIAccessStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("cli-access-\(UUID().uuidString).json")
        )
    }

    private struct Answer {
        let status: Int
        let body: String
        let data: Data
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
        return Answer(
            status: (response as? HTTPURLResponse)?.statusCode ?? -1,
            body: String(decoding: data, as: UTF8.self),
            data: data
        )
    }

    /// The headers Caddy adds when it forwards a phone's request.
    private static let forwarded = [
        "X-Forwarded-For": "192.168.1.44",
        "X-Forwarded-Host": "studio.example.lan:8446",
        "X-Forwarded-Proto": "https",
        "Via": "1.1 Caddy",
    ]

    private static func waitUntil(_ predicate: () -> Bool) async {
        for _ in 0 ..< 400 where !predicate() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Raises a tool approval card as a chat on this Mac does (or, with
    /// `terminalSession`, as an `osaurus agent run` does), shown by a test
    /// presenter instead of the panel.
    private static func raiseCard(
        tool: String,
        perCallApprovalOnly: Bool = false,
        terminalSession: String? = nil,
        arguments: String = #"{"url":"https://example.com"}"#
    ) -> Task<ToolPermissionPromptService.ApprovalOutcome, Never> {
        let presenter: ToolPermissionPromptService.TestPresenter = { _, _, _ in }
        return ToolPermissionPromptService.$presentationOverrideForTests.withValue(presenter) {
            ChatExecutionContext.$terminalReviewerSession.withValue(terminalSession) {
                Task { @MainActor in
                    await ToolPermissionPromptService.requestApprovalOutcome(
                        toolName: tool,
                        description: "Test card",
                        argumentsJSON: arguments,
                        perCallApprovalOnly: perCallApprovalOnly
                    )
                }
            }
        }
    }

    private static func cards(_ answer: Answer) throws -> [[String: Any]] {
        let json = try #require(try JSONSerialization.jsonObject(with: answer.data) as? [String: Any])
        return try #require(json["approvals"] as? [[String: Any]])
    }

    // MARK: - Owner

    @Test func owner_listsAMacChatsCard_andAnswersItThroughThePanel() async throws {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let keys = try Self.keys()
        let tool = "owner_approval_probe_" + UUID().uuidString.prefix(8).lowercased()
        let task = Self.raiseCard(tool: tool)
        await Self.waitUntil { !ToolPermissionPromptService.ownerPrompts.isEmpty }
        let id = try #require(ToolPermissionPromptService.ownerPrompts.first?.id)

        let server = try await Self.startServer(
            validator: keys.validator,
            trustLoopback: true,
            cliAccessStore: Self.cliStore()
        )
        let list = try await Self.send(
            "GET",
            "/v1/approvals",
            token: keys.allAgents,
            headers: Self.forwarded,
            server: server
        )
        let answer = try await Self.send(
            "POST",
            "/approvals/\(id.uuidString)",
            token: keys.allAgents,
            body: #"{"decision":"allow_once"}"#,
            headers: Self.forwarded,
            server: server
        )
        let again = try await Self.send(
            "POST",
            "/approvals/\(id.uuidString)",
            token: keys.allAgents,
            body: #"{"decision":"deny"}"#,
            server: server
        )
        await server.shutdown()

        #expect(list.status == 200, "\(list.body)")
        let card = try #require(try Self.cards(list).first)
        #expect(card["id"] as? String == id.uuidString)
        #expect(card["tool"] as? String == tool)
        #expect(card["arguments"] as? String == #"{"url":"https://example.com"}"#)
        #expect(card["presented"] as? Bool == true)
        #expect(card["truncated"] as? Bool == false)
        #expect(card["session_id"] == nil, "a chat's card names no terminal session")
        #expect(answer.status == 200, "\(answer.body)")
        #expect(answer.body == #"{"decision":"allow_once","ok":true}"#)
        #expect(await task.value == .allowOnce, "the waiting run hears the answer")
        #expect(ToolPermissionPromptService.openPromptCount == 0, "the panel lets the card go")
        let item = AttentionCenter.shared.item(id: id)
        #expect(item?.resolution?.outcome == .approved)
        // Recorded as what answered: the API, from this Mac, by this key.
        #expect(item?.resolution?.surface == .api)
        let decider = try #require(item?.resolution?.decidedBy)
        #expect(decider.kind == .owner)
        let label = try #require(decider.deviceLabel)
        #expect(label.contains(L("API key")) && label.contains(L("This Mac")), "\(label)")
        #expect(!label.contains(keys.allAgents), "never the key itself")
        #expect(again.status == 404 && again.body.contains("approval_not_pending"), "\(again.body)")
    }

    @Test func owner_answersAreNarrowedToWhatTheCardOffers() async throws {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let keys = try Self.keys()
        let task = Self.raiseCard(tool: "web_fetch", perCallApprovalOnly: true)
        await Self.waitUntil { !ToolPermissionPromptService.ownerPrompts.isEmpty }
        let card = try #require(ToolPermissionPromptService.ownerPrompts.first)
        #expect(!card.offersRunLease)

        let server = try await Self.startServer(
            validator: keys.validator,
            trustLoopback: true,
            cliAccessStore: Self.cliStore()
        )
        let answer = try await Self.send(
            "POST",
            "/approvals/\(card.id.uuidString)",
            token: keys.allAgents,
            body: #"{"decision":"always_allow","confirm":true}"#,
            server: server
        )
        await server.shutdown()

        #expect(answer.body == #"{"decision":"allow_once","ok":true}"#, "\(answer.body)")
        #expect(await task.value == .allowOnce, "a per-call card cannot be pre-granted from another device")
    }

    /// `always_allow` lets the tool run for every agent; the Mac asks before
    /// it, so the API needs `"confirm": true` too.
    @Test func owner_alwaysAllow_needsConfirm() async throws {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let keys = try Self.keys()
        let tool = "owner_always_probe_" + UUID().uuidString.prefix(8).lowercased()
        defer { ToolRegistry.shared.clearPolicy(for: tool) }
        let task = Self.raiseCard(tool: tool)
        await Self.waitUntil { !ToolPermissionPromptService.ownerPrompts.isEmpty }
        let id = try #require(ToolPermissionPromptService.ownerPrompts.first?.id)

        let server = try await Self.startServer(
            validator: keys.validator,
            trustLoopback: true,
            cliAccessStore: Self.cliStore()
        )
        let bare = try await Self.send(
            "POST",
            "/approvals/\(id.uuidString)",
            token: keys.allAgents,
            body: #"{"decision":"always_allow"}"#,
            server: server
        )
        let declined = try await Self.send(
            "POST",
            "/approvals/\(id.uuidString)",
            token: keys.allAgents,
            body: #"{"decision":"always_allow","confirm":false}"#,
            server: server
        )
        let stillOpen = ToolPermissionPromptService.ownerPrompts.contains { $0.id == id }
        let confirmed = try await Self.send(
            "POST",
            "/approvals/\(id.uuidString)",
            token: keys.allAgents,
            body: #"{"decision":"always_allow","confirm":true}"#,
            server: server
        )
        await server.shutdown()

        #expect(bare.status == 400 && bare.body.contains("confirmation_required"), "\(bare.body)")
        #expect(declined.status == 400 && declined.body.contains("confirmation_required"), "\(declined.body)")
        #expect(stillOpen, "an unconfirmed always_allow leaves the card waiting")
        #expect(confirmed.status == 200 && confirmed.body == #"{"decision":"always_allow","ok":true}"#)
        #expect(await task.value == .alwaysAllow)
        #expect(ToolRegistry.shared.configuredPolicy(for: tool) == .auto)
    }

    /// A card's arguments are cut to 16 KB in the list, and say so.
    @Test func owner_listCapsArguments() async throws {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let keys = try Self.keys()
        let big = #"{"text":""# + String(repeating: "é", count: 20_000) + #""}"#
        let task = Self.raiseCard(tool: "owner_big_args_probe", arguments: big)
        await Self.waitUntil { !ToolPermissionPromptService.ownerPrompts.isEmpty }

        let server = try await Self.startServer(
            validator: keys.validator,
            trustLoopback: true,
            cliAccessStore: Self.cliStore()
        )
        let list = try await Self.send("GET", "/approvals", token: keys.allAgents, server: server)
        await server.shutdown()

        let card = try #require(try Self.cards(list).first)
        let arguments = try #require(card["arguments"] as? String)
        #expect(card["truncated"] as? Bool == true)
        #expect(arguments.utf8.count <= HTTPHandler.maxApprovalArgumentsBytes)
        #expect(arguments.utf8.count > HTTPHandler.maxApprovalArgumentsBytes - 4)
        #expect(big.hasPrefix(arguments))
        ToolPermissionPromptService.resetForTesting()
        #expect(await task.value == .denied)
    }

    @Test func cappedApprovalArguments_keepsShortArgumentsWhole() {
        let (kept, cut) = HTTPHandler.cappedApprovalArguments(#"{"a":1}"#)
        #expect(kept == #"{"a":1}"# && !cut)
        let exact = String(repeating: "a", count: HTTPHandler.maxApprovalArgumentsBytes)
        #expect(HTTPHandler.cappedApprovalArguments(exact) == (exact, false))
    }

    /// An answer from inside the Secure Channel is the owner on another
    /// device; from this Mac, the owner here. Both name the key by its
    /// short id and the `api` surface.
    @Test func ownerAnswerer_recordsKeyAndTransport() async throws {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let remote = ToolPermissionPromptService.OwnerAnswerer(keyId: "abcdef0123456789", transport: .secureChannel)
        #expect(remote.participant.kind == .ownerDevice)
        #expect(remote.participant.deviceLabel?.contains("abcdef01") == true)
        #expect(remote.participant.deviceLabel?.contains("abcdef012") == false, "a short id, not the nonce")
        #expect(remote.participant.deviceLabel?.contains(L("Secure Channel")) == true)
        let local = ToolPermissionPromptService.OwnerAnswerer(keyId: nil, transport: .loopback)
        #expect(local.participant.kind == .owner)
        #expect(local.participant.deviceLabel == L("This Mac"))

        let task = Self.raiseCard(tool: "owner_secure_probe")
        await Self.waitUntil { !ToolPermissionPromptService.ownerPrompts.isEmpty }
        let id = try #require(ToolPermissionPromptService.ownerPrompts.first?.id)
        let applied = ToolPermissionPromptService.resolveFromOwnerAPI(id: id, outcome: .denied, answeredBy: remote)
        #expect(applied == .denied)
        #expect(await task.value == .denied)
        let resolution = AttentionCenter.shared.item(id: id)?.resolution
        #expect(resolution?.surface == .api)
        let decider = try #require(resolution?.decidedBy)
        #expect(decider.kind == .ownerDevice)
        #expect(ParticipantFormatter.short(decider).contains("abcdef01"), "\(ParticipantFormatter.short(decider))")
    }

    @Test func owner_refusesUnknownCardsBadDecisionsAndBadIds() async throws {
        let keys = try Self.keys()
        let server = try await Self.startServer(
            validator: keys.validator,
            trustLoopback: true,
            cliAccessStore: Self.cliStore()
        )
        let unknown = try await Self.send(
            "POST",
            "/approvals/\(UUID().uuidString)",
            token: keys.allAgents,
            body: #"{"decision":"deny"}"#,
            server: server
        )
        let badDecision = try await Self.send(
            "POST",
            "/approvals/\(UUID().uuidString)",
            token: keys.allAgents,
            body: #"{"decision":"maybe"}"#,
            server: server
        )
        let noBody = try await Self.send(
            "POST",
            "/approvals/\(UUID().uuidString)",
            token: keys.allAgents,
            body: "{}",
            server: server
        )
        let badId = try await Self.send(
            "POST",
            "/approvals/not-a-uuid",
            token: keys.allAgents,
            body: #"{"decision":"deny"}"#,
            server: server
        )
        await server.shutdown()

        #expect(unknown.status == 404 && unknown.body.contains("approval_not_pending"), "\(unknown.body)")
        #expect(badDecision.status == 400 && badDecision.body.contains("bad_request"), "\(badDecision.body)")
        #expect(noBody.status == 400, "\(noBody.body)")
        #expect(badId.status == 400 && badId.body.contains("invalid_approval_id"), "\(badId.body)")
    }

    // MARK: - Terminal

    /// The terminal keeps its contract: with `session` it sees and answers
    /// only its own run's cards; without one, its token is not the owner's.
    @Test func cli_keepsItsOwnSessionsCards_andIsNotTheOwner() async throws {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let keys = try Self.keys()
        let store = Self.cliStore()
        let cli = [CLIAccessStore.headerName: store.mint(label: "agent")]
        let session = "cli-" + UUID().uuidString
        let chat = Self.raiseCard(tool: "chat_probe")
        let terminal = Self.raiseCard(tool: "terminal_probe", terminalSession: session)
        await Self.waitUntil { ToolPermissionPromptService.ownerPrompts.count == 2 }
        let terminalId = try #require(ToolPermissionPromptService.terminalPrompts(session: session).first?.id)

        let server = try await Self.startServer(validator: keys.validator, trustLoopback: true, cliAccessStore: store)
        let own = try await Self.send("GET", "/approvals?session=\(session)", headers: cli, server: server)
        let all = try await Self.send("GET", "/approvals", headers: cli, server: server)
        let ownerView = try await Self.send("GET", "/approvals", token: keys.allAgents, server: server)
        let answerAll = try await Self.send(
            "POST",
            "/approvals/\(terminalId.uuidString)",
            body: #"{"decision":"allow_once"}"#,
            headers: cli,
            server: server
        )
        let answerOwn = try await Self.send(
            "POST",
            "/approvals/\(terminalId.uuidString)",
            body: #"{"decision":"deny","session":"\#(session)"}"#,
            headers: cli,
            server: server
        )
        await server.shutdown()

        #expect(own.status == 200, "\(own.body)")
        let ownCards = try Self.cards(own)
        #expect(ownCards.map { $0["tool"] as? String } == ["terminal_probe"])
        #expect(ownCards.first?["session_id"] as? String == session)
        #expect(all.status == 403 && all.body.contains("cli_only"), "\(all.body)")
        let ownerCards = try Self.cards(ownerView)
        #expect(Set(ownerCards.compactMap { $0["tool"] as? String }) == ["chat_probe", "terminal_probe"])
        #expect(ownerCards.first { $0["tool"] as? String == "terminal_probe" }?["session_id"] as? String == session)
        #expect(answerAll.status == 403 && answerAll.body.contains("cli_only"), "\(answerAll.body)")
        #expect(answerOwn.status == 200 && answerOwn.body == #"{"ok":true}"#, "\(answerOwn.body)")
        #expect(await terminal.value == .denied)
        ToolPermissionPromptService.resetForTesting()
        #expect(await chat.value == .denied)
    }

    // MARK: - Refusals

    @Test func scopedKey_appToken_andBrowserOrigin_areRefused() async throws {
        let keys = try Self.keys()
        let server = try await Self.startServer(
            validator: keys.validator,
            trustLoopback: true,
            cliAccessStore: Self.cliStore()
        )
        let id = UUID().uuidString
        let decision = #"{"decision":"deny"}"#
        let scopedList = try await Self.send("GET", "/approvals", token: keys.scoped, server: server)
        let scopedAnswer = try await Self.send(
            "POST",
            "/approvals/\(id)",
            token: keys.scoped,
            body: decision,
            server: server
        )
        let app = [LocalAPIKeyPolicy.appTokenHeaderName: LocalAPIKeyPolicy.appSessionToken]
        let appList = try await Self.send("GET", "/approvals", headers: app, server: server)
        let appAnswer = try await Self.send("POST", "/approvals/\(id)", body: decision, headers: app, server: server)
        // Even an origin Allowed Origins lists: a page never answers a card.
        let listed = ["Origin": "https://allowed.example"]
        let listedList = try await Self.send(
            "GET",
            "/approvals",
            token: keys.allAgents,
            headers: listed,
            server: server
        )
        let listedAnswer = try await Self.send(
            "POST",
            "/approvals/\(id)",
            token: keys.allAgents,
            body: decision,
            headers: listed,
            server: server
        )
        let unlisted = try await Self.send(
            "GET",
            "/approvals",
            token: keys.allAgents,
            headers: ["Origin": "https://evil.example"],
            server: server
        )
        let noKey = try await Self.send("GET", "/approvals", server: server)
        await server.shutdown()

        #expect(scopedList.status == 403, "\(scopedList.body)")
        #expect(scopedAnswer.status == 403, "\(scopedAnswer.body)")
        #expect(appList.status == 403 && appList.body.contains("owner_only"), "\(appList.body)")
        #expect(appAnswer.status == 403 && appAnswer.body.contains("owner_only"), "\(appAnswer.body)")
        #expect(listedList.status == 403 && listedList.body.contains("owner_only"), "\(listedList.body)")
        #expect(listedAnswer.status == 403 && listedAnswer.body.contains("owner_only"), "\(listedAnswer.body)")
        #expect(unlisted.status == 403 && unlisted.body.contains("browser_origin_refused"), "\(unlisted.body)")
        #expect(noKey.status == 401, "\(noKey.body)")
    }

    /// A harness's per-process agent token (`OSAURUS_AGENT_TOKEN` as a
    /// Bearer, or the bridge grant header) is confined to inference and
    /// MCP: it never lists or answers a card.
    @Test func harnessAgentToken_isRefused() async throws {
        let keys = try Self.keys()
        let token = HarnessGrantStore.shared.mint(agentId: UUID(), allowsConfigWrites: false)
        defer { HarnessGrantStore.shared.revoke(token) }
        let server = try await Self.startServer(
            validator: keys.validator,
            trustLoopback: true,
            cliAccessStore: Self.cliStore()
        )
        let id = UUID().uuidString
        let decision = #"{"decision":"deny"}"#
        let bridge = [HarnessGrantStore.headerName: token]
        let bearerList = try await Self.send("GET", "/approvals", token: token, server: server)
        let bearerAnswer = try await Self.send("POST", "/approvals/\(id)", token: token, body: decision, server: server)
        let bridgeList = try await Self.send("GET", "/approvals", headers: bridge, server: server)
        let bridgeAnswer = try await Self.send(
            "POST",
            "/approvals/\(id)",
            body: decision,
            headers: bridge,
            server: server
        )
        await server.shutdown()

        for answer in [bearerList, bearerAnswer, bridgeList, bridgeAnswer] {
            #expect(answer.status == 403 && answer.body.contains("harness_token_scope"), "\(answer.body)")
        }
    }

    /// Traffic the relay tunnels in arrives on loopback but is remote: an
    /// all-agents key in plain HTTP gets the Secure Channel demand.
    @Test func relayOrigin_plaintext_isRefused() async throws {
        let keys = try Self.keys()
        let server = try await Self.startServer(
            validator: keys.validator,
            trustLoopback: true,
            cliAccessStore: Self.cliStore()
        )
        let relay = [HTTPHandler.relayOriginHeaderName: "1"]
        let list = try await Self.send("GET", "/approvals", token: keys.allAgents, headers: relay, server: server)
        let answer = try await Self.send(
            "POST",
            "/approvals/\(UUID().uuidString)",
            token: keys.allAgents,
            body: #"{"decision":"deny"}"#,
            headers: relay,
            server: server
        )
        await server.shutdown()

        #expect(list.status == 426 && list.body.contains("secure_channel_required"), "\(list.body)")
        #expect(answer.status == 426 && answer.body.contains("secure_channel_required"), "\(answer.body)")
    }

    @Test func remotePlaintextOwner_needsTheSecureChannel() async throws {
        let keys = try Self.keys()
        let server = try await Self.startServer(
            validator: keys.validator,
            trustLoopback: false,
            cliAccessStore: Self.cliStore()
        )
        let list = try await Self.send("GET", "/approvals", token: keys.allAgents, server: server)
        let answer = try await Self.send(
            "POST",
            "/approvals/\(UUID().uuidString)",
            token: keys.allAgents,
            body: #"{"decision":"deny"}"#,
            server: server
        )
        await server.shutdown()

        #expect(list.status == 426 && list.body.contains("secure_channel_required"), "\(list.body)")
        #expect(answer.status == 426 && answer.body.contains("secure_channel_required"), "\(answer.body)")
    }
}
