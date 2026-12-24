// Copyright © 2026 osaurus.

import Foundation
import Testing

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
            for try await line in bytes.lines {
                frame += line + "\n"
                guard line.hasPrefix("data: ") else { continue }
                frames.append(frame)
                frame = ""
                if done(frames) { break }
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
