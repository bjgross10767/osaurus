// Copyright © 2026 osaurus.

import Foundation
import Testing
import os

@testable import OsaurusCore

/// The live chat routes over HTTP. Who may call them is also checked with
/// every other chat route (`ChatsAPIRouteTests.everyRoute`).
@MainActor
@Suite("ChatMessages routes", .serialized)
struct ChatMessagesRouteTests {
    private typealias Routes = ChatsAPIRouteTests

    private func withServer(
        _ body: @MainActor @Sendable @escaping (ChatsRouteTestServer, PhoneChat, [String: String]) async throws -> Void
    ) async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let server = try await startChatsRouteTestServer(validator: .forAlice(), trustLoopback: true)
            let result: Result<Void, any Error>
            do { result = .success(try await body(server, chat, try Routes.ownerKey())) } catch {
                result = .failure(error)
            }
            await server.shutdown()
            try result.get()
        }
    }

    private func message(_ text: String, _ client: UUID = UUID()) -> String {
        #"{"client_message_id":"\#(client.uuidString)","text":"\#(text)"}"#
    }

    @Test("the whole path: queue, list, take back, interrupt, stop, and quick answers while busy")
    func overHTTP() async throws {
        try await withServer { server, chat, owner in
            let base = "/chats/\(chat.id.uuidString)"
            try await chat.busy()
            var times: [Duration] = []
            let clients = (0 ..< 20).map { _ in UUID() }
            for (index, client) in clients.enumerated() {
                let began = ContinuousClock.now
                let answer = try await Routes.send(
                    server,
                    "POST",
                    index % 2 == 0 ? "\(base)/messages" : "/v1\(base)/messages",
                    headers: owner,
                    body: message("m\(index)", client)
                )
                times.append(ContinuousClock.now - began)
                #expect(answer.status == 202, "\(answer.text)")
                #expect(answer.noSniff == "nosniff")
            }
            times.sort()
            print("ChatMessages POST while busy: median \(times[10]), slowest \(times[19])")
            #expect(times[10] < .milliseconds(500))

            let list = try await Routes.send(server, "GET", "\(base)/messages", headers: owner).object()
            #expect((list["messages"] as? [[String: Any]])?.count == 20)
            #expect(list["replying"] as? Bool == true)
            let reply = try #require(list["reply_id"] as? String)
            let rows = try await Routes.send(server, "GET", "/chats", headers: owner).object()["chats"]
            let row = try #require((rows as? [[String: Any]])?.first { $0["id"] as? String == chat.id.uuidString })
            #expect(row["replying"] as? Bool == true && row["reply_id"] as? String == reply)

            for _ in 0 ..< 2 {
                let deleted = try await Routes.send(
                    server,
                    "DELETE",
                    "\(base)/messages/\(clients[19].uuidString.lowercased())",
                    headers: owner
                )
                #expect(deleted.status == 200)
            }
            let stale = try await Routes.send(
                server,
                "POST",
                "\(base)/stop",
                headers: owner,
                body: #"{"reply_id":"\#(UUID().uuidString)"}"#
            ).object()
            #expect(stale["stopped"] as? Bool == false && stale["stale"] as? Bool == true)
            #expect(stale["reply_id"] as? String == reply)
            let stopped = try await Routes.send(
                server,
                "POST",
                "\(base)/stop",
                headers: owner,
                body: #"{"reply_id":"\#(reply)"}"#
            ).object()
            #expect(stopped["stopped"] as? Bool == true && stopped["stale"] as? Bool == false)
            chat.replies.endAll()
            try await chat.settled()
            #expect(chat.sent.last == (0 ..< 19).map { "m\($0)" }.joined(separator: "\n\n"))
            let idle = try await Routes.send(server, "POST", "\(base)/stop", headers: owner).object()
            #expect(idle["stopped"] as? Bool == false && idle["reply_id"] is NSNull)
        }
    }

    // MARK: - The release switch

    private static func routes(_ chat: UUID) -> [(String, String, String?)] {
        let base = "/chats/\(chat.uuidString)"
        return [
            ("POST", "\(base)/messages", #"{"client_message_id":"\#(UUID().uuidString)","text":"x"}"#),
            ("GET", "\(base)/messages", nil),
            ("DELETE", "\(base)/messages/\(UUID().uuidString)", nil),
            ("GET", "\(base)/events", nil),
            ("POST", "\(base)/stop", nil),
        ]
    }

    /// Held until the owner releases it. Whoever flips the constant changes
    /// this test with it.
    @Test("the queue is not released: not advertised, and its routes answer like unknown ones")
    func notReleased() async throws {
        #expect(!ChatMessagesAPI.phoneMessageQueueIsReleased)
        try await withServer { server, chat, owner in
            ChatMessagesAPI.availabilityForTesting.withLock { $0 = nil }
            // Stops here when released: a served stream would never end below.
            try #require(!ChatMessagesAPI.isAvailable)
            #expect(!HTTPHandler.connectFeatures.contains("chat_messages"))
            let agent = try await Routes.send(server, "GET", "/agents/\(Agent.defaultId.uuidString)", headers: owner)
            #expect(!agent.text.contains("chat_messages"))
            let unknown = try await Routes.send(server, "GET", "/chats/\(chat.id.uuidString)/nothing", headers: owner)
            #expect(unknown.status == 404)
            for prefix in ["", "/v1", "/api"] {
                for (method, path, body) in Self.routes(chat.id) {
                    let answer = try await Routes.send(server, method, prefix + path, headers: owner, body: body)
                    #expect(answer.status == 404 && answer.body == unknown.body, "\(method) \(prefix)\(path)")
                }
                for method in ["PUT", "PATCH", "GET"] {
                    let path = "\(prefix)/chats/nope/stop"
                    #expect(try await Routes.send(server, method, path, headers: owner).status == 404)
                }
            }
            #expect(ChatMessageQueue.shared.currentMessages(in: chat.id).isEmpty && chat.sent.isEmpty)
            for path in ["/chats", "/chats/\(chat.id.uuidString)"] {
                let rows = try await Routes.send(server, "GET", path, headers: owner)
                #expect(rows.status == 200 && !rows.text.contains("replying") && !rows.text.contains("reply_id"))
            }
            // Released, the same requests are served and it is advertised.
            ChatMessagesAPI.availabilityForTesting.withLock { $0 = true }
            #expect(HTTPHandler.connectFeatures.contains("chat_messages"))
            #expect(try await Routes.send(server, "GET", Self.routes(chat.id)[1].1, headers: owner).status == 200)
        }
    }

    @Test("only the all-agents key, outside a browser, gets through to any live route", arguments: [false, true])
    func whoMayCall(released: Bool) async throws {
        try await PhoneChat.run {
            ChatMessagesAPI.availabilityForTesting.withLock { $0 = released }
            let chat = PhoneChat()
            let agent = try AgentKey.deriveAddress(masterKey: TestKeys.alicePrivateKey, index: 3)
            let agentKey = AgentKey.derive(masterKey: TestKeys.alicePrivateKey, index: 3)
            let validator = APIKeyValidator(
                agentAddresses: [agent],
                masterAddress: TestKeys.aliceAddress,
                effectiveWhitelist: [TestKeys.aliceAddress.lowercased(), agent.lowercased()],
                revocationSnapshot: RevocationSnapshot(revokedKeys: [], counterThresholds: [:]),
                hasKeys: true
            )
            let store = makeChatsRouteCLIAccessStore()
            let server = try await startChatsRouteTestServer(
                validator: validator,
                trustLoopback: true,
                cliAccessStore: store,
                allowedOrigins: ["https://listed.example"]
            )
            let owner = try Routes.ownerKey()
            let scoped = try TokenBuilder.build(
                privateKey: agentKey,
                iss: agent,
                aud: agent,
                nonce: UUID().uuidString
            )
            let relay = [HTTPHandler.relayOriginHeaderName: "1"]
            let callers: [(String, [String: String], Int, String)] = [
                ("no key", [:], 401, "authentication_error"),
                ("bad key", ["Authorization": "Bearer osk-v1.bogus"], 401, "authentication_error"),
                ("agent key", ["Authorization": "Bearer \(scoped)"], 403, "agent_scope_denied"),
                ("cli token", [CLIAccessStore.headerName: store.mint(label: "x")], 403, "owner_key_required"),
                (
                    "app token", [LocalAPIKeyPolicy.appTokenHeaderName: LocalAPIKeyPolicy.appSessionToken], 403,
                    "owner_key_required"
                ),
                ("page", owner.merging(["Origin": "https://evil.example"]) { $1 }, 403, "browser_origin_refused"),
                ("listed page", owner.merging(["Origin": "https://listed.example"]) { $1 }, 403, "owner_key_required"),
                ("relay", owner.merging(relay) { $1 }, 426, "secure_channel_required"),
            ]
            let result: Result<Void, any Error>
            do {
                for (name, headers, status, code) in callers {
                    for (method, path, body) in Self.routes(chat.id) {
                        let answer = try await Routes.send(server, method, path, headers: headers, body: body)
                        let label: Comment = "\(name): \(method) \(path): \(answer.status) \(answer.text)"
                        #expect(answer.status == status && answer.text.contains(code), label)
                    }
                }
                result = .success(())
            } catch { result = .failure(error) }
            await server.shutdown()
            try result.get()
            #expect(chat.sent.isEmpty && ChatMessageQueue.shared.currentMessages(in: chat.id).isEmpty)
        }
    }

    /// A server that checks keys as the app's does, against the real
    /// revocations, with a phone's key that is on the Mac's list.
    private func withListedKey(
        expiresIn: TimeInterval? = nil,
        revocations: @escaping @Sendable (AccessKeyInfo) -> RevocationSnapshot = { _ in
            RevocationStore.shared.snapshot()
        },
        _ body:
            @MainActor @Sendable @escaping (ChatsRouteTestServer, PhoneChat, [String: String], AccessKeyInfo)
            async throws -> Void
    ) async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let end = expiresIn.map { Date(timeIntervalSinceNow: $0) }
            let info = AccessKeyInfo(
                id: UUID(),
                label: "Phone",
                prefix: "",
                nonce: UUID().uuidString,
                cnt: 1,
                iss: TestKeys.aliceAddress,
                aud: TestKeys.aliceAddress,
                createdAt: Date(),
                expiration: .never,
                expiresAt: end
            )
            let token = try TokenBuilder.build(
                privateKey: TestKeys.alicePrivateKey,
                iss: info.iss,
                aud: info.aud,
                nonce: info.nonce,
                cnt: info.cnt,
                exp: end.map { Int($0.timeIntervalSince1970) }
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let list = try encoder.encode([info])
            try await LockableKeychain.run { _ in
                Keychain.write(service: OsaurusKeychainServices.accessKeys, account: "key-metadata", data: list)
                APIKeyManager.shared.reload()
                defer {
                    Keychain._setBackendForTesting(nil)
                    APIKeyManager.shared.reload()
                }
                let server = try await startChatsRouteTestServer(
                    validator: .forAlice(),
                    trustLoopback: true,
                    validatorProvider: {
                        APIKeyValidator(
                            agentAddresses: [],
                            masterAddress: TestKeys.aliceAddress,
                            effectiveWhitelist: [TestKeys.aliceAddress],
                            revocationSnapshot: revocations(info),
                            hasKeys: true
                        )
                    }
                )
                let result: Result<Void, any Error>
                do {
                    result = .success(try await body(server, chat, ["Authorization": "Bearer \(token)"], info))
                } catch { result = .failure(error) }
                await server.shutdown()
                try result.get()
            }
        }
    }

    @Test("revoking a key ends its stream and stops the messages it left", .timeLimit(.minutes(1)))
    func revokedKey() async throws {
        try await withListedKey { server, chat, phone, info in
            let base = "/chats/\(chat.id.uuidString)"
            let (left, other) = (UUID(), UUID())
            try await chat.busy()
            let answer = try await Routes.send(
                server,
                "POST",
                "\(base)/messages",
                headers: phone,
                body: message("left by the phone", left)
            )
            #expect(answer.status == 202)
            let events = try await events(
                server,
                "\(base)/events",
                headers: phone,
                until: { _ in false },
                meanwhile: {
                    try await waitUntil { ChatEventHub.shared.openStreams == 1 }
                    try await Task.sleep(for: .milliseconds(100))
                    APIKeyManager.shared.revoke(id: info.id)
                    try await chat.post(other, "not for them")
                }
            )
            #expect(events.map(\.name) == ["state"])
            try await waitUntil { ChatEventHub.shared.openStreams == 0 }
            #expect(try await Routes.send(server, "GET", "\(base)/messages", headers: phone).status == 401)
            chat.replies.endAll()
            try await waitUntil { chat.status(other) == .done }
            #expect(chat.sent == ["typed on the Mac", "not for them"])
            let row = try #require(await chat.message(left))
            #expect(row["reason"] as? String == "key_revoked" && row["text"] as? String == "left by the phone")
            try await chat.settled()
        }
    }

    @Test("a key of the owner's that is not on this Mac's list, or revoked there, is refused at once")
    func unlistedKey() async throws {
        try await withListedKey { server, chat, phone, info in
            try await chat.busy()
            func post(_ headers: [String: String]) async throws -> Routes.Response {
                try await Routes.send(
                    server,
                    "POST",
                    "/chats/\(chat.id.uuidString)/messages",
                    headers: headers,
                    body: message("hi")
                )
            }
            let elsewhere = try Routes.ownerKey()
            let refused = try await post(elsewhere)
            #expect(refused.status == 403 && refused.text.contains("key_not_accepted"), "\(refused.text)")
            #expect(ChatMessageQueue.shared.currentMessages(in: chat.id).isEmpty)
            #expect(try await post(phone).status == 202)

            // The revocations could not be read at launch: the list knows.
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let list = try encoder.encode([info.withRevoked()])
            Keychain.write(service: OsaurusKeychainServices.accessKeys, account: "key-metadata", data: list)
            APIKeyManager.shared.reload()
            #expect(APIKeyManager.shared.knows(nonce: info.nonce) == false)
            #expect(try await post(phone).status == 403)
            chat.replies.endAll()
            try await chat.settled()
            #expect(chat.sent == ["typed on the Mac"])
        }
    }

    @Test(
        "a stream ends when its key does, and one revoked while the request came in never begins",
        .timeLimit(.minutes(1))
    )
    func endedKey() async throws {
        try await withListedKey(expiresIn: 3) { server, chat, phone, _ in
            let began = ContinuousClock.now
            let events = try await events(
                server,
                "/chats/\(chat.id.uuidString)/events",
                headers: phone,
                until: { _ in false }
            )
            #expect(events.map(\.name) == ["state"])
            // Not only at the next heartbeat, 15 seconds in.
            #expect(began.duration(to: .now) < .seconds(12))
            try await waitUntil { ChatEventHub.shared.openStreams == 0 }
        }
        // Revoked while the request is checked against what was true before,
        // which its stream must not go by.
        try await withListedKey(revocations: { info in
            guard ChatEventHub.shared.openStreams == 0 else { return RevocationStore.shared.snapshot() }
            RevocationStore.shared.revokeKey(address: info.iss, nonce: info.nonce)
            return RevocationSnapshot(revokedKeys: [], counterThresholds: [:])
        }) { server, chat, phone, _ in
            var received: [StreamedEvent] = []
            do {
                received = try await events(
                    server,
                    "/chats/\(chat.id.uuidString)/events",
                    headers: phone,
                    until: { _ in true }
                )
            } catch let error as URLError
                where error.code == .cannotParseResponse || error.code == .networkConnectionLost
            {
                // Hung up before the client had the head of the response.
            }
            #expect(received.isEmpty)
            try await waitUntil { ChatEventHub.shared.openStreams == 0 }
        }
    }

    @Test("while the queue can't be read a stream is refused like the list, never shown empty", .timeLimit(.minutes(1)))
    func unreadableQueue() async throws {
        try await withServer { server, chat, owner in
            try FileManager.default.createDirectory(at: ChatMessageStore.folder, withIntermediateDirectories: true)
            try Data("damaged".utf8).write(
                to: ChatMessageStore.folder.appendingPathComponent("\(chat.id.uuidString).json")
            )
            await chat.relaunch()
            for path in ["messages", "events"] {
                let answer = try await Routes.send(
                    server,
                    "GET",
                    "/chats/\(chat.id.uuidString)/\(path)",
                    headers: owner
                )
                #expect(answer.status == 500 && answer.text.contains("storage_failed"), "\(path)")
            }
        }
    }

    @Test("bad requests and unknown chats are refused with a code")
    func refusals() async throws {
        try await withServer { server, chat, owner in
            let base = "/chats/\(chat.id.uuidString)"
            let none = "/chats/\(UUID().uuidString)"
            let wanted: [(String, String, String?, Int, String?)] = [
                ("POST", "\(base)/messages", "nope", 400, "invalid_request"),
                ("POST", "\(base)/messages", #"{"client_message_id":"x","text":"a"}"#, 400, "invalid_request"),
                ("POST", "/chats/nope/messages", message("a"), 400, "invalid_request"),
                ("POST", "\(none)/messages", message("a"), 404, "chat_not_found"),
                ("GET", "\(none)/messages", nil, 404, "chat_not_found"),
                ("GET", "\(none)/events", nil, 404, "chat_not_found"),
                ("POST", "\(none)/stop", nil, 404, "chat_not_found"),
                ("POST", "\(base)/stop", #"{"reply_id":"x"}"#, 400, "invalid_request"),
                ("DELETE", "\(base)/messages/x", nil, 400, "invalid_request"),
                ("DELETE", "\(base)/messages/\(UUID().uuidString)", nil, 404, "message_not_found"),
                ("PUT", "\(base)/messages", "{}", 405, nil),
                ("POST", "\(base)/events", "{}", 405, nil),
                ("GET", "\(base)/stop", nil, 405, nil),
            ]
            for (method, path, body, status, code) in wanted {
                let answer = try await Routes.send(server, method, path, headers: owner, body: body)
                #expect(answer.status == status, "\(method) \(path): \(answer.text)")
                if let code { #expect(answer.text.contains("\"\(code)\""), "\(method) \(path): \(answer.text)") }
            }
        }
    }

    @Test("what is said never reaches the activity log")
    func nothingLogged() async throws {
        try await withServer { server, chat, owner in
            let secret = "zebra-\(UUID().uuidString)"
            chat.replies.endAll()
            let answer = try await Routes.send(
                server,
                "POST",
                "/chats/\(chat.id.uuidString)/messages",
                headers: owner,
                body: message(secret)
            )
            #expect(answer.status == 202)
            _ = try await Routes.send(server, "GET", "/chats/\(chat.id.uuidString)/messages", headers: owner)
            try await chat.settled()
            let rows = InsightsService.shared.logs.filter { $0.path.contains(chat.id.uuidString) }
            #expect(!rows.isEmpty)
            for row in rows { #expect(!"\(row)".contains(secret)) }
        }
    }

    /// Reads events of a stream until `done`.
    private func events(
        _ server: ChatsRouteTestServer,
        _ path: String,
        headers: [String: String],
        until done: @escaping @Sendable ([String]) -> Bool,
        meanwhile: @MainActor () async throws -> Void = {}
    ) async throws -> [StreamedEvent] {
        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)\(path)")!)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("text/event-stream") == true)
        let reader = Task.detached { () -> [String] in
            var frames: [String] = []
            var frame = ""
            // `lines` leaves out the empty ones, and data ends every event.
            do {
                for try await line in bytes.lines {
                    frame += line + "\n"
                    guard line.hasPrefix("data: ") else { continue }
                    frames.append(frame)
                    frame = ""
                    if done(frames) { break }
                }
            } catch {
                // The server hung up in the middle of the response.
            }
            return frames
        }
        // The client goes away: nothing else tells the server.
        defer { bytes.task.cancel() }
        try await meanwhile()
        return try await reader.value.map(StreamedEvent.init)
    }

    @Test("a stream tells a reply from its message to its end, resumes, and frees its place")
    func stream() async throws {
        try await withServer { server, chat, owner in
            let path = "/chats/\(chat.id.uuidString)/events"
            let client = UUID()
            let events = try await events(
                server,
                path,
                headers: owner,
                until: { frames in
                    frames.contains { $0.contains("turn_finished") }
                        && frames.last?.contains(#""replying":false"#) == true
                },
                meanwhile: {
                    try await waitUntil { ChatEventHub.shared.openStreams == 1 }
                    // A stream the watcher has joined sees what follows.
                    try await Task.sleep(for: .milliseconds(100))
                    #expect(try await chat.post(client, "hi").status == 202)
                    try await waitUntil { chat.replies.count == 1 }
                    chat.replies.say("Hello")
                    try await waitUntil { chat.session.turns.last?.content == "Hello" }
                    chat.replies.say(" world")
                    try await waitUntil { chat.session.turns.last?.content == "Hello world" }
                    chat.replies.end()
                    try await chat.settled()
                }
            )
            #expect(events.first?.name == "state")
            let names = events.map(\.name)
            let start = try #require(names.firstIndex(of: "replying"))
            let end = try #require(names.firstIndex(of: "turn_finished"))
            #expect(start < end)
            let text = events.filter { $0.name == "text" }.compactMap { $0.data["delta"] as? String }.joined()
            #expect(text == "Hello world")
            #expect(events[end].data["outcome"] as? String == "done")
            let id = ChatMessageRecord.messageId(chatId: chat.id, clientId: client).uuidString
            #expect(events[end].data["turn_id"] as? String == id)
            let statuses = events.filter { $0.name == "message" }.compactMap { $0.data["status"] as? String }
            #expect(statuses.last == "done" && statuses.contains("running"))

            // The connection went away: its place is free again.
            try await waitUntil { ChatEventHub.shared.openStreams == 0 }
            var resuming = owner
            resuming["Last-Event-ID"] = events[start].id
            let missed = events.count - start - 1
            let again = try await self.events(server, path, headers: resuming, until: { $0.count == missed + 1 })
            #expect(again.dropLast().map(\.id) == events[(start + 1)...].map(\.id))
            #expect(again.last?.name == "replying")
            let lost = try await self.events(
                server,
                "\(path)?last_event_id=0-1",
                headers: owner,
                until: { $0.count == 2 }
            )
            #expect(lost.map(\.name) == ["resync", "state"])
            try await waitUntil { ChatEventHub.shared.openStreams == 0 }
        }
    }

    @Test("a stream shows a reply already under way, and more streams than allowed are refused")
    func streamLimits() async throws {
        try await withServer { server, chat, owner in
            let path = "/chats/\(chat.id.uuidString)/events"
            try await chat.busy()
            chat.replies.say("so far")
            try await waitUntil { chat.session.turns.last?.content == "so far" }
            let events = try await events(server, path, headers: owner, until: { !$0.isEmpty })
            #expect(events[0].data["replying"] as? Bool == true)
            #expect((events[0].data["text"] as? [[String: Any]])?.first?["text"] as? String == "so far")
            try await waitUntil { ChatEventHub.shared.openStreams == 0 }
            let tokens = (0 ..< ChatEventHub.maxStreamsPerChat).compactMap { _ in ChatEventHub.shared.reserve(chat.id) }
            let refused = try await Routes.send(server, "GET", path, headers: owner)
            #expect(refused.status == 429 && refused.text.contains("too_many_streams"))
            for token in tokens { ChatEventHub.shared.leave(chat.id, token: token) }
            chat.replies.endAll()
            try await chat.idle()
        }
    }
}
