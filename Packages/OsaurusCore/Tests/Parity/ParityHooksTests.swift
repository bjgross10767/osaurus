// Copyright © 2026 osaurus.

import Foundation
import NIOHTTP1
import Testing

@testable import OsaurusCore

/// What one event stream got.
final class EventRecorder: ChatEventReceiver, @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [String] = []
    func deliver(_ frames: [String], fresh _: Bool) { lock.withLock { self.frames += frames } }
    func end() {}
    var raw: [String] { lock.withLock { frames } }
    var events: [StreamedEvent] { raw.map(StreamedEvent.init) }
}

@Suite("Parity hooks", .serialized)
struct ParityHooksTests {
    // MARK: - Routes

    @Test func findsAFeaturesRoutesAndLeavesOtherPathsAlone() throws {
        let answer: ParityRoute.Handler = { .json(["ids": $0.ids]) }
        let one = ParityRoute(.GET, "/chats/{chat}/things/{thing}", handle: answer)
        let start = ParityRoute(.POST, "/chats", handle: answer)
        let features = [ParityFeature(routes: [one]), ParityFeature(routes: [start])]
        func route(_ method: HTTPMethod, _ path: String) -> Result<ChatsAPI.Route, ChatsAPI.Reply>? {
            ParityFeatures.route(method: method, path: path, in: features)
        }
        #expect(try route(.GET, "/chats/a/things/b")?.get() == .feature(one, ids: ["a", "b"]))
        #expect(try route(.POST, "/chats")?.get() == .feature(start, ids: []))
        guard case .failure(let refusal) = route(.PUT, "/chats/a/things/b") else {
            Issue.record("a wrong method was routed")
            return
        }
        #expect(refusal.status == .methodNotAllowed && PhoneChat.Answer(refusal).code == "method_not_allowed")
        for path in ["/chats/a", "/chats/a/things", "/chats/a/things/", "/chats/a/things/b/c", "/chats/", "/chatsx"] {
            #expect(route(.GET, path) == nil, "\(path)")
        }
        #expect(ParityFeatures.route(method: .POST, path: "/chats", in: []) == nil)
    }

    @MainActor
    @Test func unknownPathsAnswerAsWithoutFeatures() async throws {
        let owner = try ChatsAPIRouteTests.ownerKey()
        let server = try await startChatsRouteTestServer(validator: .forAlice(), trustLoopback: true)
        defer { Task { await server.shutdown() } }
        let chat = "/chats/\(UUID().uuidString)"
        for path in ["\(chat)/unknown", "\(chat)/unknown/more"] {
            let result = try await ChatsAPIRouteTests.send(server, "GET", path, headers: owner)
            #expect(result.status == 404)
            #expect(result.text == #"{"error":{"message":"Unknown chats route.","type":"not_found_error"}}"#)
        }
        let elsewhere = try await ChatsAPIRouteTests.send(server, "GET", "/unknown", headers: owner)
        #expect(elsewhere.status == 404 && elsewhere.text == "Not Found")
    }

    @Test func aChatRouteNeedsAChat() async {
        let route = ParityRoute.chat(.GET, "thing") { _, _ in .json([:]) }
        #expect(route.path == "/chats/{chat}/thing")
        let malformed = PhoneChat.Answer(await route.handle(ParityRequest(ids: ["nope"])))
        #expect(malformed.status == 400 && malformed.code == "invalid_request")
    }

    // MARK: - Rows

    @Test func rowsTakeExtraFieldsButKeepTheirOwn() {
        let chat = ChatSessionData(title: "Trip")
        let extras = ChatRowExtras(all: [
            { ["waits": $0.title == "Trip", "title": "mine"] }, { _ in ["quick": false] },
        ])
        let plain = ChatMetadataListing.row(for: chat, agents: .init())
        let row = ChatMetadataListing.row(for: chat, agents: .init(), extras: extras)
        #expect(Set(row.keys) == Set(plain.keys).union(["waits", "quick"]))
        #expect(row["waits"] as? Bool == true && row["title"] as? String == "Trip")
        let list = ChatMetadataListing.responseObject(
            sessions: [chat],
            query: .init(),
            agents: .init(),
            extras: extras
        )
        #expect((list["chats"] as? [[String: Any]])?.first?["quick"] as? Bool == false)
    }

    // MARK: - Events

    @MainActor private final class Light {
        var isOn = false
    }

    @MainActor
    @Test func anIdleChatReportsWhatItsFeaturesShow() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let light = Light()
            let watcher = ChatEventWatcher.shared
            let hub = ChatEventHub.shared
            let session = try #require(await ChatMessagesAPI.chat(chat.id))
            let before = watcher.sources
            defer { watcher.sources = before }

            func follow(after id: String? = nil) async throws -> (EventRecorder, UUID) {
                let receiver = EventRecorder()
                let token = try #require(hub.reserve(chat.id))
                await watcher.follow(session, token: token, receiver: receiver, lastEventId: id)
                await hub.drain()
                return (receiver, token)
            }

            watcher.sources = [
                ChatEventSource(
                    state: { chat, _ in ["light": light.isOn, "titled": chat.title] },
                    events: { _, old, new in
                        [.init(name: "light", data: ["was": old["light"] ?? NSNull(), "is": new["light"] ?? NSNull()])]
                    }
                )
            ]
            let (first, token) = try await follow()
            #expect(first.events.map(\.name) == ["state"])
            #expect(first.events[0].data["light"] as? Bool == false && first.events[0].data["titled"] is String)
            #expect(first.events[0].data["messages"] is [Any])

            // Nobody replies and nobody reports it: the watcher looks.
            light.isOn = true
            try await waitUntil { first.events.count > 1 }
            #expect(first.events[1].name == "light")
            #expect(first.events[1].data["was"] as? Bool == false && first.events[1].data["is"] as? Bool == true)

            // What happens between two streams is kept for the second.
            hub.leave(chat.id, token: token)
            light.isOn = false
            let (second, other) = try await follow(after: first.events[1].id)
            #expect(second.events.map(\.name) == ["light", "replying"])
            let (third, last) = try await follow()
            #expect(third.events.map(\.name) == ["state"] && third.events[0].data["light"] as? Bool == false)
            for token in [other, last] { hub.leave(chat.id, token: token) }
            watcher.chatDeleted(chat.id)
        }
    }

    @Test func withoutFeaturesStateIsAsItWas() async throws {
        let hub = ChatEventHub()
        let (chat, receiver) = (UUID(), EventRecorder())
        let token = try #require(hub.reserve(chat))
        hub.join(
            chat,
            token: token,
            receiver: receiver,
            lastEventId: nil,
            frame: .init(),
            messages: "[]",
            secrets: [:]
        )
        await hub.drain()
        let expected =
            #"data: {"replying":false,"reply_id":null,"text":[],"turn_id":null,"tools":[],"messages":[]}"# + "\n\n"
        #expect(receiver.raw.first?.hasSuffix(expected) == true, "\(receiver.raw)")
    }

    // MARK: - Shared answers

    @Test func confirmationNamesWhatToConfirm() throws {
        let reply = ChatsAPI.Reply.confirmationRequired("Sure?", ["confirm": ["sandbox_off"], "code": "other"])
        let error = try #require(PhoneChat.Answer(reply).object["error"] as? [String: Any])
        #expect(reply.status == .conflict)
        #expect(error["code"] as? String == "confirmation_required" && error["type"] as? String == "conflict_error")
        #expect(error["message"] as? String == "Sure?" && error["confirm"] as? [String] == ["sandbox_off"])
    }

    /// The digests of queued messages are on disk, so they never change.
    @Test func digestsStayTheSame() throws {
        #expect(
            RequestDigest.of([Data("ab".utf8), nil, Data()])
                == "e88ec04873ca6ce1a41650e365cd84e620947ee56378ccf1f514de4df51b343f"
        )
        let body = ChatMessagesAPI.Body(
            client: UUID(),
            text: "hi",
            model: "m",
            reasoning: nil,
            items: [.document(filename: "a.txt", fileExtension: "txt", Data("x".utf8))]
        )
        #expect(ChatMessagesAPI.digest(of: body) == "3313fa059c95a63d39686c948c738425f46aefe5b7e96f3a133aa3ed0918eee0")
        #expect(RequestDigest.of([Data("a".utf8), Data("b".utf8)]) != RequestDigest.of([Data("ab".utf8), Data()]))
    }

    private actor Work {
        private(set) var runs = 0
        func run(_ status: HTTPResponseStatus = .ok) async -> ChatsAPI.Reply {
            runs += 1
            let run = runs
            try? await Task.sleep(for: .milliseconds(50))
            return .json(["run": run], status: status)
        }
    }

    @Test func aResendGetsTheFirstAnswer() async throws {
        let (answers, work, id) = (ResendAnswers(lifetime: 600), Work(), UUID())
        async let one = answers.answer(id, digest: "a") { await work.run() }
        async let two = answers.answer(id, digest: "a") { await work.run() }
        let both = [try #require(await one), try #require(await two)].map(PhoneChat.Answer.init)
        #expect(both.allSatisfy { $0.object["run"] as? Int == 1 }, "the second waits for the first")
        #expect(both.compactMap { $0.object["duplicate"] as? Bool }.sorted { !$0 && $1 } == [false, true])
        #expect(await answers.answer(id, digest: "b") { await work.run() } == nil, "another request")

        let later = Date().addingTimeInterval(601)
        let again = try #require(await answers.answer(id, digest: "a", now: later) { await work.run() })
        #expect(PhoneChat.Answer(again).object["run"] as? Int == 2, "forgotten after its lifetime")
    }

    @Test func aRefusalIsNotKept() async throws {
        let (answers, work, id) = (ResendAnswers(), Work(), UUID())
        let refused = try #require(await answers.answer(id, digest: "a") { await work.run(.conflict) })
        #expect(refused.status == .conflict && PhoneChat.Answer(refused).object["duplicate"] == nil)
        let done = try #require(await answers.answer(id, digest: "a") { await work.run() })
        #expect(PhoneChat.Answer(done).object["run"] as? Int == 2)
        #expect(PhoneChat.Answer(done).object["duplicate"] as? Bool == false)
    }
}
