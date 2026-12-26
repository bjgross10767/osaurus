//
//  ChatsAPITests.swift
//  OsaurusCoreTests
//
//  The per-chat routes (`ChatsAPI`): read one chat's turns and images,
//  rename, archive, pin, delete, truncate, read its context usage. Only the
//  owner's all-agents key, on loopback (a reverse proxy included) or inside
//  the Secure Channel, never from a browser; the CLI and app tokens get
//  `owner_key_required`.
//

import Foundation
import NIOHTTP1
import Testing

@testable import OsaurusCore

// MARK: - Parsing and shapes

struct ChatsAPIParsingTests {
    private static let chat = UUID()
    private static let turn = UUID()

    @Test func routesEveryShape() throws {
        let id = Self.chat.uuidString
        let turn = Self.turn.uuidString
        let cases: [(HTTPMethod, String, ChatsAPI.Route)] = [
            (.GET, "/chats/\(id)", .detail(Self.chat)),
            (.PATCH, "/chats/\(id)", .update(Self.chat)),
            (.DELETE, "/chats/\(id)", .delete(Self.chat)),
            (.POST, "/chats/\(id)/truncate", .truncate(Self.chat)),
            (.GET, "/chats/\(id)/context", .context(Self.chat)),
            (.GET, "/chats/\(id)/turns/\(turn)/images/2", .image(chat: Self.chat, turn: Self.turn, index: 2)),
        ]
        for (method, path, expected) in cases {
            #expect(try ChatsAPI.route(method: method, path: path).get() == expected, "\(method) \(path)")
        }
    }

    @Test func refusesBadRoutes() {
        let id = Self.chat.uuidString
        let cases: [(HTTPMethod, String, UInt)] = [
            (.POST, "/chats/\(id)", 405),
            (.GET, "/chats/\(id)/truncate", 405),
            (.DELETE, "/chats/\(id)/context", 405),
            (.GET, "/chats/\(id)/unknown", 404),
            (.GET, "/chats/\(id)/turns/x", 404),
            (.GET, "/chats/not-a-uuid", 400),
            (.PATCH, "/chats/not-a-uuid", 400),
            (.GET, "/chats/\(id)/turns/not-a-uuid/images/0", 400),
            (.GET, "/chats/\(id)/turns/\(Self.turn.uuidString)/images/-1", 400),
            (.GET, "/chats/\(id)/turns/\(Self.turn.uuidString)/images/one", 400),
        ]
        for (method, path, status) in cases {
            guard case .failure(let reply) = ChatsAPI.route(method: method, path: path) else {
                Issue.record("\(method) \(path) routed")
                continue
            }
            #expect(reply.status.code == status, "\(method) \(path)")
        }
    }

    @Test func parsesPages() throws {
        #expect(try ChatsAPI.parsePage([:]).get() == ChatsAPI.Page(before: nil, limit: 50))
        let before = UUID()
        #expect(
            try ChatsAPI.parsePage(["before": before.uuidString, "limit": "200"]).get()
                == ChatsAPI.Page(before: before, limit: 200)
        )
        #expect(try ChatsAPI.parsePage(["detail": "full"]).get() == ChatsAPI.Page(limit: 20, full: true))
        #expect(
            try ChatsAPI.parsePage(["detail": "full", "limit": "200"]).get() == ChatsAPI.Page(limit: 20, full: true),
            "full detail clamps limit"
        )
        #expect(try ChatsAPI.parsePage(["detail": "full", "limit": "5"]).get() == ChatsAPI.Page(limit: 5, full: true))
        #expect(try ChatsAPI.parsePage(["detail": "default"]).get() == ChatsAPI.Page())
        for bad in [["limit": "0"], ["limit": "201"], ["limit": "x"], ["before": "nope"], ["detail": "all"]] {
            guard case .failure(let reply) = ChatsAPI.parsePage(bad) else {
                Issue.record("\(bad) parsed")
                continue
            }
            #expect(reply.status == .badRequest)
        }
    }

    @Test func parsesPatches() throws {
        func parse(_ json: String) -> Result<ChatsAPI.Patch, ChatsAPI.Reply> { ChatsAPI.parsePatch(Data(json.utf8)) }
        #expect(try parse(#"{"title":"  New name  "}"#).get() == ChatsAPI.Patch(title: "New name"))
        #expect(try parse(#"{"archived":true}"#).get() == ChatsAPI.Patch(archived: true))
        #expect(try parse(#"{"pinned":false,"other":1}"#).get() == ChatsAPI.Patch(pinned: false))
        #expect(try parse(#"{"title":"Line one\nline\ttwo\u0007"}"#).get().title == "Line one line two")
        let long = String(repeating: "a", count: 300)
        #expect(try parse(#"{"title":"\#(long)"}"#).get().title?.count == ChatsAPI.maxTitleLength)
        for bad in [
            "", "[]", "{}", #"{"other":1}"#, #"{"title":""}"#, #"{"title":"   "}"#, #"{"title":3}"#,
            #"{"archived":"yes"}"#, #"{"archived":1}"#, #"{"pinned":null}"#,
        ] {
            guard case .failure(let reply) = parse(bad) else {
                Issue.record("\(bad) parsed")
                continue
            }
            #expect(reply.status == .badRequest, "\(bad)")
        }
    }

    @Test func parsesTruncate() throws {
        let id = UUID()
        #expect(try ChatsAPI.parseTruncate(Data(#"{"from_turn_id":"\#(id.uuidString)"}"#.utf8)).get() == id)
        for bad in ["", "{}", #"{"from_turn_id":"x"}"#, #"{"turn":"\#(id.uuidString)"}"#] {
            guard case .failure(let reply) = ChatsAPI.parseTruncate(Data(bad.utf8)) else {
                Issue.record("\(bad) parsed")
                continue
            }
            #expect(reply.status == .badRequest)
        }
    }

    /// A chat with a tool call that succeeded, one that failed and one with
    /// no result, a PNG attachment, thinking, and a document.
    static func richSession() -> ChatSessionData {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])
        let calls = [
            ToolCall(
                id: "call_ok",
                type: "function",
                function: ToolCallFunction(name: "web_search", arguments: "ARGS-MARKER")
            ),
            ToolCall(id: "call_bad", type: "function", function: ToolCallFunction(name: "read_file", arguments: "{}")),
            ToolCall(id: "call_wait", type: "function", function: ToolCallFunction(name: "shell", arguments: "{}")),
        ]
        let turns = [
            ChatTurnData(
                role: .user,
                content: "look this up",
                attachments: [
                    Attachment.image(png),
                    Attachment.document(filename: "notes.txt", content: "DOC-MARKER", fileSize: 10),
                ],
                createdAt: Date(timeIntervalSince1970: 1_800_000_000)
            ),
            ChatTurnData(
                role: .assistant,
                content: "searching",
                toolCalls: calls,
                toolResults: ["call_ok": "OUTPUT-MARKER"],
                thinking: "THINKING-MARKER"
            ),
            ChatTurnData(role: .tool, content: "[REJECTED] no", toolCallId: "call_bad"),
            ChatTurnData(role: .assistant, content: "done"),
        ]
        return ChatSessionData(title: "Rich", turns: turns, folderPath: "/Users/someone/FOLDER-MARKER")
    }

    @Test func detailCarriesTurnsAsLabelsOnly() throws {
        let session = Self.richSession()
        let object = try ChatsAPI.detailObject(session: session, page: ChatsAPI.Page(), agents: .init()).get()
        let turns = try #require(object["turns"] as? [[String: Any]])
        #expect(turns.compactMap { $0["text"] as? String } == ["done", "searching", "look this up"])
        #expect(object["next_before"] is NSNull)
        let chat = try #require(object["chat"] as? [String: Any])
        #expect(chat["id"] as? String == session.id.uuidString)

        let assistant = turns[1]
        let keys: Set = ["id", "role", "created_at", "text", "tool_calls", "tool_calls_total", "images"]
        #expect(Set(assistant.keys) == keys)
        #expect(turns.allSatisfy { $0["thinking"] == nil && $0["documents"] == nil })
        let calls = try #require(assistant["tool_calls"] as? [[String: Any]])
        #expect(calls.compactMap { $0["name"] as? String } == ["web_search", "read_file", "shell"])
        #expect(calls.compactMap { $0["status"] as? String } == ["ok", "error", "pending"])
        #expect(calls.allSatisfy { Set($0.keys) == ["id", "name", "status"] })

        let user = turns[2]
        #expect(user["role"] as? String == "user")
        #expect((user["created_at"] as? String).flatMap(ChatMetadataListing.parseDate) != nil)
        let images = try #require(user["images"] as? [[String: Any]])
        #expect(images.count == 1)
        #expect(images[0]["index"] as? Int == 0)
        #expect(images[0]["mime"] as? String == "image/png")
        #expect(images[0]["size"] as? Int == 12)
        #expect(
            images[0]["url"] as? String
                == "/chats/\(session.id.uuidString)/turns/\(session.turns[0].id.uuidString)/images/0"
        )

        let data = try JSONSerialization.data(withJSONObject: object)
        let text = String(decoding: data, as: UTF8.self)
        for marker in ["ARGS-MARKER", "OUTPUT-MARKER", "THINKING-MARKER", "DOC-MARKER", "FOLDER-MARKER", "REJECTED"] {
            #expect(!text.contains(marker), "leaked \(marker)")
        }
    }

    @Test func replyTextNamesNoMacPath() throws {
        let file = OsaurusPaths.generatedImages().appendingPathComponent("x.png")
        let session = ChatSessionData(turns: [
            ChatTurnData(role: .system, content: "SYSTEM-MARKER"),
            ChatTurnData(role: .user, content: "draw"),
            ChatTurnData(role: .assistant, content: "Here: ![cat](\(file.absoluteString))"),
        ])
        let object = try ChatsAPI.detailObject(session: session, page: ChatsAPI.Page(), agents: .init()).get()
        let turns = try #require(object["turns"] as? [[String: Any]])
        #expect(turns.compactMap { $0["role"] as? String } == ["assistant", "user"], "system turns are not listed")
        let reply = try #require(turns.first?["text"] as? String)
        #expect(reply.contains("generated-images/x.png"))
        #expect(!reply.contains(OsaurusPaths.generatedImages().deletingLastPathComponent().path), "\(reply)")
        let body = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        #expect(!body.contains("SYSTEM-MARKER"))
    }

    @Test func pagesNewestFirst() throws {
        let turns = (0 ..< 7).map { ChatTurnData(role: $0 % 2 == 0 ? .user : .assistant, content: "t\($0)") }
        let session = ChatSessionData(turns: turns)
        func page(_ before: UUID?, _ limit: Int) throws -> (texts: [String], next: String?) {
            let object = try ChatsAPI.detailObject(
                session: session,
                page: ChatsAPI.Page(before: before, limit: limit),
                agents: .init()
            ).get()
            let rows = try #require(object["turns"] as? [[String: Any]])
            return (rows.compactMap { $0["text"] as? String }, object["next_before"] as? String)
        }
        let first = try page(nil, 3)
        #expect(first.texts == ["t6", "t5", "t4"])
        #expect(first.next == turns[4].id.uuidString)
        let second = try page(turns[4].id, 3)
        #expect(second.texts == ["t3", "t2", "t1"])
        let third = try page(turns[1].id, 3)
        #expect(third.texts == ["t0"])
        #expect(third.next == nil)
        let exact = try page(turns[3].id, 3)
        #expect(exact.texts == ["t2", "t1", "t0"])
        #expect(exact.next == nil)

        let unknown = ChatsAPI.detailObject(
            session: session,
            page: ChatsAPI.Page(before: UUID()),
            agents: .init()
        )
        guard case .failure(let reply) = unknown else {
            Issue.record("unknown before accepted")
            return
        }
        #expect(reply.status == .notFound)
    }

    @Test func fullDetailCarriesThinkingToolBodiesAndDocumentText() throws {
        let session = Self.richSession()
        let object = try ChatsAPI.detailObject(session: session, page: ChatsAPI.Page(full: true), agents: .init())
            .get()
        let turns = try #require(object["turns"] as? [[String: Any]])
        let assistant = turns[1]
        #expect(assistant["thinking"] as? String == "THINKING-MARKER")
        #expect(assistant["thinking_truncated"] as? Bool == false)
        let calls = try #require(assistant["tool_calls"] as? [[String: Any]])
        #expect(calls.compactMap { $0["arguments"] as? String } == ["ARGS-MARKER", "{}", "{}"])
        #expect(calls[0]["output"] as? String == "OUTPUT-MARKER")
        #expect(calls[1]["output"] as? String == "[REJECTED] no", "a folded tool turn's result")
        #expect(calls[2]["output"] is NSNull, "no result yet")
        #expect(calls.allSatisfy { $0["truncated"] as? Bool == false })

        let user = turns[2]
        #expect(user["thinking"] is NSNull)
        let documents = try #require(user["documents"] as? [[String: Any]])
        #expect(documents.count == 1)
        #expect(Set(documents[0].keys) == ["filename", "size", "text", "truncated"])
        #expect(documents[0]["filename"] as? String == "notes.txt")
        #expect(documents[0]["text"] as? String == "DOC-MARKER")
        #expect(documents[0]["size"] as? Int == 10)
        #expect(documents[0]["truncated"] as? Bool == false)

        let body = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        #expect(!body.contains("FOLDER-MARKER"))
    }

    /// Each full-detail text stops at 64 KB, on a character boundary, and
    /// says so; data folder paths in it go relative like reply text.
    @Test func fullDetailCapsTextAndNamesNoMacPath() throws {
        let root = OsaurusPaths.root().path
        let file = OsaurusPaths.generatedImages().appendingPathComponent("x.png").path
        let long = String(repeating: "é", count: ChatsAPI.maxFullTextBytes)  // 2 bytes each
        let call = ToolCall(
            id: "call_1",
            type: "function",
            function: ToolCallFunction(name: "read_file", arguments: #"{"path":"\#(file)"}"#)
        )
        let session = ChatSessionData(turns: [
            ChatTurnData(
                role: .user,
                content: "read",
                attachments: [
                    Attachment.document(filename: "/Users/someone/PATH-MARKER/big.txt", content: long, fileSize: 9)
                ]
            ),
            ChatTurnData(
                role: .assistant,
                content: "ok",
                toolCalls: [call],
                toolResults: ["call_1": long + file],
                thinking: "looking at \(file)"
            ),
        ])
        let object = try ChatsAPI.detailObject(session: session, page: ChatsAPI.Page(full: true), agents: .init())
            .get()
        let turns = try #require(object["turns"] as? [[String: Any]])
        let reply = turns[0]
        let thinking = try #require(reply["thinking"] as? String)
        #expect(thinking.contains("generated-images/x.png"))
        let calls = try #require(reply["tool_calls"] as? [[String: Any]])
        #expect((calls[0]["arguments"] as? String)?.contains("generated-images/x.png") == true)
        let output = try #require(calls[0]["output"] as? String)
        #expect(output.utf8.count == ChatsAPI.maxFullTextBytes)
        #expect(output.allSatisfy { $0 == "é" })
        #expect(calls[0]["truncated"] as? Bool == true)

        let document = try #require((turns[1]["documents"] as? [[String: Any]])?.first)
        #expect(document["filename"] as? String == "big.txt", "the name only, never its folder")
        #expect((document["text"] as? String)?.utf8.count == ChatsAPI.maxFullTextBytes)
        #expect(document["truncated"] as? Bool == true)

        let body = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        #expect(!body.contains(root), "\(body.prefix(300))")
        #expect(!body.contains("PATH-MARKER"))

        let odd = String(repeating: "a", count: ChatsAPI.maxFullTextBytes - 1) + "é"
        let cut = ChatsAPI.cappedText(odd)
        #expect(cut.truncated)
        #expect(cut.text.utf8.count == ChatsAPI.maxFullTextBytes - 1, "never half a character")
        let short = ChatsAPI.cappedText("short")
        #expect(short.text == "short" && !short.truncated)
    }

    /// A full turn carries at most 50 tool calls and 50 documents and says
    /// when it was cut; default detail keeps every call label.
    @Test func fullDetailCapsCallsAndDocumentsPerTurn() throws {
        let calls = (0 ..< ChatsAPI.maxFullToolCalls + 5).map {
            ToolCall(id: "call_\($0)", type: "function", function: ToolCallFunction(name: "t", arguments: "{}"))
        }
        let documents = (0 ..< ChatsAPI.maxFullDocuments + 2).map {
            Attachment.document(filename: "d\($0).txt", content: "x", fileSize: 1)
        }
        let session = ChatSessionData(turns: [
            ChatTurnData(role: .user, content: "many", attachments: documents),
            ChatTurnData(role: .assistant, content: "ok", toolCalls: calls),
            ChatTurnData(role: .user, content: "few", attachments: [documents[0]]),
        ])
        let full = try #require(
            try ChatsAPI.detailObject(session: session, page: ChatsAPI.Page(full: true), agents: .init()).get()["turns"]
                as? [[String: Any]]
        )
        #expect((full[0]["documents"] as? [Any])?.count == 1)
        #expect(full[0]["truncated"] as? Bool == false)
        #expect((full[1]["tool_calls"] as? [Any])?.count == ChatsAPI.maxFullToolCalls)
        #expect(full[1]["truncated"] as? Bool == true)
        #expect((full[2]["documents"] as? [Any])?.count == ChatsAPI.maxFullDocuments)
        #expect(full[2]["truncated"] as? Bool == true)

        let plain = try #require(
            try ChatsAPI.detailObject(session: session, page: ChatsAPI.Page(), agents: .init()).get()["turns"]
                as? [[String: Any]]
        )
        #expect((plain[1]["tool_calls"] as? [Any])?.count == calls.count)
        #expect(plain.allSatisfy { $0["truncated"] == nil })
    }

    /// A page stops before the turn that would pass the byte budget, and
    /// `next_before` resumes at the first turn left out; a single turn over
    /// the budget still goes out so paging always moves.
    @Test func pageStopsAtTheByteBudget() throws {
        let big = String(repeating: "a", count: 1000)
        let turns = (0 ..< 6).map { ChatTurnData(role: $0 % 2 == 0 ? .user : .assistant, content: "\($0)" + big) }
        let session = ChatSessionData(turns: turns)
        func page(_ before: UUID?, budget: Int) throws -> (texts: [String], next: String?) {
            let object = try ChatsAPI.detailObject(
                session: session,
                page: ChatsAPI.Page(before: before, limit: 50),
                agents: .init(),
                byteBudget: budget
            ).get()
            let rows = try #require(object["turns"] as? [[String: Any]])
            let firsts = rows.compactMap { ($0["text"] as? String)?.first.map(String.init) }
            return (firsts, object["next_before"] as? String)
        }
        let first = try page(nil, budget: 3500)
        #expect(first.texts == ["5", "4"], "two turns fit 3500 bytes beside the chat row, three do not")
        #expect(first.next == turns[4].id.uuidString)
        let second = try page(turns[4].id, budget: 3500)
        #expect(second.texts == ["3", "2"], "the next page starts at the first turn left out")

        let tiny = try page(nil, budget: 10)
        #expect(tiny.texts == ["5"], "never an empty page")
        #expect(tiny.next == turns[5].id.uuidString)

        let all = try page(nil, budget: ChatsAPI.maxResponseBytes)
        #expect(all.texts.count == 6)
        #expect(all.next == nil)
    }

    /// A document whose blob hash is not a content hash (a synced reference
    /// could carry `../`) is left out instead of read.
    @Test func skipsDocumentsWithMalformedHashes() throws {
        let good = Attachment.document(filename: "ok.txt", content: "GOOD-MARKER", fileSize: 11)
        let upper = String(repeating: "A", count: 64)
        let session = ChatSessionData(turns: [
            ChatTurnData(
                role: .user,
                content: "read",
                attachments: [
                    good,
                    Attachment(kind: .documentRef(filename: "escape.txt", hash: "../../../etc/passwd", fileSize: 5)),
                    Attachment(kind: .documentRef(filename: "upper.txt", hash: upper, fileSize: 5)),
                ]
            )
        ])
        let turns = try #require(
            try ChatsAPI.detailObject(session: session, page: ChatsAPI.Page(full: true), agents: .init()).get()["turns"]
                as? [[String: Any]]
        )
        let documents = try #require(turns.first?["documents"] as? [[String: Any]])
        #expect(documents.compactMap { $0["filename"] as? String } == ["ok.txt"])
        #expect(documents.first?["text"] as? String == "GOOD-MARKER")
    }

    /// Secrets the agent can hand a sandbox exec are masked in tool
    /// arguments, tool output and thinking, the way sandbox tools mask them.
    @Test func fullDetailMasksSecrets() throws {
        let secret = "sk-live-SECRET-VALUE-123"
        let call = ToolCall(
            id: "call_1",
            type: "function",
            function: ToolCallFunction(name: "shell", arguments: #"{"cmd":"echo \#(secret)"}"#)
        )
        let session = ChatSessionData(turns: [
            ChatTurnData(role: .user, content: "print it"),
            ChatTurnData(
                role: .assistant,
                content: "done",
                toolCalls: [call],
                toolResults: ["call_1": "API_KEY=\(secret)"],
                thinking: "the key is \(secret)"
            ),
        ])
        let object = try ChatsAPI.detailObject(
            session: session,
            page: ChatsAPI.Page(full: true),
            agents: .init(),
            mask: ToolDetailMask(secrets: ["API_KEY": secret])
        ).get()
        let body = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        #expect(!body.contains(secret), "\(body)")
        let turn = try #require((object["turns"] as? [[String: Any]])?.first)
        #expect((turn["thinking"] as? String)?.contains("[REDACTED:API_KEY]") == true)
        let toolCall = try #require((turn["tool_calls"] as? [[String: Any]])?.first)
        #expect((toolCall["output"] as? String)?.contains("[REDACTED:API_KEY]") == true)
        #expect((toolCall["arguments"] as? String)?.contains("[REDACTED:API_KEY]") == true)
    }
}

// MARK: - HTTP

@Suite(.serialized)
struct ChatsAPIRouteTests {
    struct Response {
        let status: Int
        let body: Data
        let contentType: String?
        let noSniff: String?
        var text: String { String(decoding: body, as: UTF8.self) }
        func object() throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        }
    }

    static func send(
        _ server: ChatsRouteTestServer,
        _ method: String,
        _ pathAndQuery: String,
        headers: [String: String] = [:],
        body: String? = nil
    ) async throws -> Response {
        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)\(pathAndQuery)")!)
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        return Response(
            status: http?.statusCode ?? -1,
            body: data,
            contentType: http?.value(forHTTPHeaderField: "Content-Type"),
            noSniff: http?.value(forHTTPHeaderField: "X-Content-Type-Options")
        )
    }

    static func ownerKey() throws -> [String: String] {
        let token = try TokenBuilder.build(
            privateKey: TestKeys.alicePrivateKey,
            iss: TestKeys.aliceAddress,
            aud: TestKeys.aliceAddress
        )
        return ["Authorization": "Bearer \(token)"]
    }

    /// Every route, as (method, path, body), for a chat that need not exist.
    static func everyRoute(_ id: UUID = UUID()) -> [(String, String, String?)] {
        let chat = id.uuidString
        return [
            ("GET", "/chats", nil),
            ("GET", "/chats?q=trip", nil),
            ("GET", "/chats/\(chat)", nil),
            ("GET", "/chats/\(chat)?detail=full", nil),
            ("GET", "/chats/\(chat)/turns/\(UUID().uuidString)/images/0", nil),
            ("PATCH", "/chats/\(chat)", #"{"title":"x"}"#),
            ("DELETE", "/chats/\(chat)", nil),
            ("POST", "/chats/\(chat)/truncate", #"{"from_turn_id":"\#(UUID().uuidString)"}"#),
            ("GET", "/chats/\(chat)/context", nil),
            ("POST", "/chats/\(chat)/messages", #"{"client_message_id":"\#(UUID().uuidString)","text":"x"}"#),
            ("GET", "/chats/\(chat)/messages", nil),
            ("DELETE", "/chats/\(chat)/messages/\(UUID().uuidString)", nil),
            ("GET", "/chats/\(chat)/events", nil),
            ("POST", "/chats/\(chat)/stop", nil),
        ]
    }

    @Test func refusesCallersWithoutTheOwnersCredential() async throws {
        let owner = try Self.ownerKey()
        let agent = try AgentKey.deriveAddress(masterKey: TestKeys.alicePrivateKey, index: 3)
        let agentKey = AgentKey.derive(masterKey: TestKeys.alicePrivateKey, index: 3)
        let validator = APIKeyValidator(
            agentAddresses: [agent],
            masterAddress: TestKeys.aliceAddress,
            effectiveWhitelist: [TestKeys.aliceAddress.lowercased(), agent.lowercased()],
            revocationSnapshot: RevocationSnapshot(revokedKeys: [], counterThresholds: [:]),
            hasKeys: true
        )
        let workspaceNonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        WorkspaceAgentAccessHost.shared.nonceIndex.insert(workspaceNonce)
        defer { WorkspaceAgentAccessHost.shared.nonceIndex.remove(workspaceNonce) }
        let scopedKeys = [
            try TokenBuilder.build(privateKey: agentKey, iss: agent, aud: agent, nonce: UUID().uuidString),
            try TokenBuilder.build(privateKey: agentKey, iss: agent, aud: agent, nonce: workspaceNonce),
        ]

        for trustLoopback in [true, false] {
            let server = try await startChatsRouteTestServer(validator: validator, trustLoopback: trustLoopback)
            defer { Task { await server.shutdown() } }
            for (method, path, body) in Self.everyRoute() {
                let label = "\(method) \(path) trustLoopback=\(trustLoopback)"
                let none = try await Self.send(server, method, path, body: body)
                #expect(none.status == 401, "no key, \(label): \(none.text)")
                #expect(none.text.contains("authentication_error"))

                let bogus = try await Self.send(
                    server,
                    method,
                    path,
                    headers: ["Authorization": "Bearer osk-v1.bogus"],
                    body: body
                )
                #expect(bogus.status == 401, "bad key, \(label)")

                // An agent-scoped key never reads or changes the owner's
                // chats, its own agent's included.
                for key in scopedKeys {
                    let scoped = try await Self.send(
                        server,
                        method,
                        path,
                        headers: ["Authorization": "Bearer \(key)"],
                        body: body
                    )
                    #expect(scoped.status == 403, "scoped key, \(label): \(scoped.text)")
                    #expect(scoped.text.contains("agent_scope_denied"), "\(label)")
                }

                var browser = owner
                browser["Origin"] = "https://evil.example"
                let fromPage = try await Self.send(server, method, path, headers: browser, body: body)
                #expect(fromPage.status == 403, "browser, \(label): \(fromPage.text)")
                #expect(fromPage.text.contains("browser_origin_refused"))
            }
        }
    }

    /// Runs `body` against a server holding one saved chat.
    @MainActor
    private static func withChat(
        trustLoopback: Bool = true,
        turns: [ChatTurnData] = [
            ChatTurnData(role: .user, content: "hello"), ChatTurnData(role: .assistant, content: "hi"),
        ],
        _ body: @MainActor @Sendable (ChatsRouteTestServer, ChatSessionData, CLIAccessStore) async throws -> Void
    ) async throws {
        try await ChatHistoryTestStorage.run {
            let db = ConversationStores.current
            try db.open()
            let session = ChatSessionData(title: "Trip plan", turns: turns)
            try db.saveSession(session)
            let store = makeChatsRouteCLIAccessStore()
            let server = try await startChatsRouteTestServer(
                validator: .forAlice(),
                trustLoopback: trustLoopback,
                cliAccessStore: store
            )
            defer { Task { await server.shutdown() } }
            try await body(server, session, store)
        }
    }

    @MainActor
    @Test func acceptsTheOwnerOnLoopbackAndRefusesPlainRemoteKeys() async throws {
        let owner = try Self.ownerKey()
        for trustLoopback in [true, false] {
            try await Self.withChat(trustLoopback: trustLoopback) { server, session, _ in
                // A reverse proxy on this Mac forwards over loopback with its
                // forwarding headers; the approved CLI is on loopback too.
                var forwarded = owner
                forwarded["X-Forwarded-For"] = "192.168.1.40"
                forwarded["X-Forwarded-Proto"] = "https"
                forwarded["Forwarded"] = "for=192.168.1.40;proto=https"
                var relayed = owner
                relayed[HTTPHandler.relayOriginHeaderName] = "1"
                // Loopback trust off (Expose to Network) makes a keyed caller
                // remote; the relay always is.
                let allowed = trustLoopback ? [("key", owner), ("forwarded", forwarded)] : []
                let remote =
                    trustLoopback
                    ? [("relay", relayed)] : [("key", owner), ("forwarded", forwarded), ("relay", relayed)]
                for (name, headers) in allowed {
                    let label = "\(name) trustLoopback=\(trustLoopback)"
                    let list = try await Self.send(server, "GET", "/chats", headers: headers)
                    #expect(list.status == 200, "\(label): \(list.text)")
                    #expect(list.text.contains(session.id.uuidString), "\(label)")
                    let detail = try await Self.send(
                        server,
                        "GET",
                        "/v1/chats/\(session.id.uuidString)",
                        headers: headers
                    )
                    #expect(detail.status == 200, "\(label): \(detail.text)")
                    #expect(detail.contentType?.hasPrefix("application/json") == true)
                }
                // A remote owner key in plain HTTP reaches no chat route, reads
                // included: chats travel only inside the Secure Channel.
                for (name, headers) in remote {
                    for (method, path, body) in Self.everyRoute(session.id) {
                        let label = "\(name) \(method) \(path) trustLoopback=\(trustLoopback)"
                        let result = try await Self.send(server, method, path, headers: headers, body: body)
                        #expect(result.status == 426, "\(label): \(result.status) \(result.text)")
                        #expect(result.text.contains("secure_channel_required"), "\(label)")
                    }
                }
                #expect(await ChatSessionStore.loadAsync(id: session.id) != nil, "a refused DELETE deleted")
            }
        }
    }

    /// The CLI token (readable by any agent shell running as the user) and
    /// the in-app token list chats but reach no chat: every per-chat route
    /// answers 403 `owner_key_required`, with loopback trust on or off. So
    /// does the owner key from a browser page, even a listed origin.
    @MainActor
    @Test func refusesTheCLIAndAppTokensEveryChatRoute() async throws {
        let owner = try Self.ownerKey()
        for trustLoopback in [true, false] {
            try await ChatHistoryTestStorage.run {
                let db = ConversationStores.current
                try db.open()
                let session = ChatSessionData(title: "Trip plan", turns: [ChatTurnData(role: .user, content: "hello")])
                try db.saveSession(session)
                let store = makeChatsRouteCLIAccessStore()
                let server = try await startChatsRouteTestServer(
                    validator: .forAlice(),
                    trustLoopback: trustLoopback,
                    cliAccessStore: store,
                    allowedOrigins: ["https://listed.example"]
                )
                defer { Task { await server.shutdown() } }
                var page = owner
                page["Origin"] = "https://listed.example"
                // With loopback trust off (Expose to Network) only the CLI
                // token still passes the gate; the others are remote callers.
                var callers: [(String, [String: String])] = [
                    ("cli", [CLIAccessStore.headerName: store.mint(label: "chats")])
                ]
                if trustLoopback {
                    callers.append(("app", [LocalAPIKeyPolicy.appTokenHeaderName: LocalAPIKeyPolicy.appSessionToken]))
                    callers.append(("listed origin", page))
                }
                for (name, headers) in callers {
                    for (method, path, body) in Self.everyRoute(session.id) {
                        let label = "\(name) \(method) \(path) trustLoopback=\(trustLoopback)"
                        let result = try await Self.send(server, method, path, headers: headers, body: body)
                        if path.hasPrefix("/chats/") {
                            #expect(result.status == 403, "\(label): \(result.status) \(result.text)")
                            #expect(result.text.contains("owner_key_required"), "\(label): \(result.text)")
                        } else {
                            #expect(result.status == 200, "\(label): \(result.status) \(result.text)")
                        }
                    }
                }
                #expect(await ChatSessionStore.loadAsync(id: session.id)?.title == "Trip plan", "a refused route acted")
            }
        }
    }

    /// `detail=full` pages at most 20 turns, whatever `limit` asks.
    @MainActor
    @Test func fullDetailClampsTheLimit() async throws {
        let owner = try Self.ownerKey()
        let turns = (0 ..< 25).map { ChatTurnData(role: $0 % 2 == 0 ? .user : .assistant, content: "t\($0)") }
        try await Self.withChat(turns: turns) { server, session, _ in
            let path = "/chats/\(session.id.uuidString)"
            let full = try await Self.send(server, "GET", "\(path)?detail=full&limit=200", headers: owner).object()
            #expect((full["turns"] as? [Any])?.count == ChatsAPI.maxFullTurnLimit)
            #expect(full["next_before"] as? String == turns[5].id.uuidString)
            let plain = try await Self.send(server, "GET", "\(path)?limit=200", headers: owner).object()
            #expect((plain["turns"] as? [Any])?.count == 25)
        }
    }

    @MainActor
    @Test func answersNotFoundAndBadRequest() async throws {
        let owner = try Self.ownerKey()
        try await Self.withChat { server, session, _ in
            for (method, path, body) in Self.everyRoute() where path.hasPrefix("/chats/") {
                let missing = try await Self.send(server, method, path, headers: owner, body: body)
                #expect(missing.status == 404, "\(method) \(path): \(missing.status) \(missing.text)")
            }
            let id = session.id.uuidString
            let bad: [(String, String, String?)] = [
                ("GET", "/chats/not-a-uuid", nil),
                ("GET", "/chats/\(id)?limit=500", nil),
                ("GET", "/chats/\(id)?before=nope", nil),
                ("GET", "/chats/\(id)?detail=everything", nil),
                ("PATCH", "/chats/\(id)", "{}"),
                ("PATCH", "/chats/\(id)", #"{"archived":"yes"}"#),
                ("PATCH", "/chats/\(id)", "not json"),
                ("POST", "/chats/\(id)/truncate", "{}"),
                ("DELETE", "/chats/not-a-uuid", nil),
                ("GET", "/chats/\(id)/turns/\(UUID().uuidString)/images/x", nil),
            ]
            for (method, path, body) in bad {
                let result = try await Self.send(server, method, path, headers: owner, body: body)
                #expect(result.status == 400, "\(method) \(path): \(result.status) \(result.text)")
            }
            let wrongTurn = try await Self.send(
                server,
                "POST",
                "/chats/\(id)/truncate",
                headers: owner,
                body: #"{"from_turn_id":"\#(UUID().uuidString)"}"#
            )
            #expect(wrongTurn.status == 404, "\(wrongTurn.text)")
            let wrongBefore = try await Self.send(
                server,
                "GET",
                "/chats/\(id)?before=\(UUID().uuidString)",
                headers: owner
            )
            #expect(wrongBefore.status == 404, "\(wrongBefore.text)")
            let wrongMethod = try await Self.send(server, "PUT", "/chats/\(id)", headers: owner)
            #expect(wrongMethod.status == 405, "\(wrongMethod.text)")
        }
    }

    @MainActor
    @Test func pagesTurnsAndServesImages() async throws {
        let owner = try Self.ownerKey()
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 9, 9, 9])
        var turns = (0 ..< 5).map { ChatTurnData(role: $0 % 2 == 0 ? .user : .assistant, content: "t\($0)") }
        turns[0].attachments = [Attachment.image(png)]
        try await Self.withChat(turns: turns) { server, session, _ in
            let id = session.id.uuidString
            var texts: [String] = []
            var cursor: String?
            repeat {
                let query = "?limit=2" + (cursor.map { "&before=\($0)" } ?? "")
                let page = try await Self.send(server, "GET", "/chats/\(id)\(query)", headers: owner)
                #expect(page.status == 200, "\(page.text)")
                let object = try page.object()
                let rows = try #require(object["turns"] as? [[String: Any]])
                texts += rows.compactMap { $0["text"] as? String }
                cursor = object["next_before"] as? String
            } while cursor != nil && texts.count < 10
            #expect(texts == ["t4", "t3", "t2", "t1", "t0"])

            let detail = try await Self.send(server, "GET", "/chats/\(id)?limit=200", headers: owner).object()
            let rows = try #require(detail["turns"] as? [[String: Any]])
            let images = try #require(rows.last?["images"] as? [[String: Any]])
            let url = try #require(images.first?["url"] as? String)
            #expect(images.first?["mime"] as? String == "image/png")

            let image = try await Self.send(server, "GET", url, headers: owner)
            #expect(image.status == 200)
            #expect(image.body == png)
            #expect(image.contentType == "image/png")
            #expect(image.noSniff == "nosniff")

            let absent = try await Self.send(
                server,
                "GET",
                url.replacingOccurrences(of: "/images/0", with: "/images/1"),
                headers: owner
            )
            #expect(absent.status == 404)
        }
    }

    @MainActor
    @Test func patchesEachField() async throws {
        let owner = try Self.ownerKey()
        try await Self.withChat { server, session, _ in
            let path = "/chats/\(session.id.uuidString)"
            let renamed = try await Self.send(server, "PATCH", path, headers: owner, body: #"{"title":"  Renamed "}"#)
            #expect(renamed.status == 200, "\(renamed.text)")
            #expect(try renamed.object()["title"] as? String == "Renamed")

            let archived = try await Self.send(server, "PATCH", path, headers: owner, body: #"{"archived":true}"#)
            #expect(try archived.object()["archived"] as? Bool == true)
            #expect(try archived.object()["title"] as? String == "Renamed")

            let pinned = try await Self.send(server, "PATCH", path, headers: owner, body: #"{"pinned":true}"#)
            #expect(try pinned.object()["pinned"] as? Bool == true)

            let unarchived = try await Self.send(
                server,
                "PATCH",
                path,
                headers: owner,
                body: #"{"archived":false,"pinned":false}"#
            )
            #expect(try unarchived.object()["archived"] as? Bool == false)
            #expect(try unarchived.object()["pinned"] as? Bool == false)

            let stored = try #require(await ChatSessionStore.loadAsync(id: session.id))
            #expect(stored.title == "Renamed")
            #expect(!stored.archived && !stored.pinned)
            #expect(stored.turns.count == 2, "a metadata patch must keep the transcript")
            let sidebar = try #require(ChatSessionsManager.shared.session(for: session.id))
            #expect(sidebar.title == "Renamed")
        }
    }

    @MainActor
    @Test func deleteRemovesTheChat() async throws {
        let owner = try Self.ownerKey()
        try await Self.withChat { server, session, _ in
            let path = "/chats/\(session.id.uuidString)"
            let deleted = try await Self.send(server, "DELETE", path, headers: owner)
            #expect(deleted.status == 204, "\(deleted.text)")
            #expect(deleted.body.isEmpty)
            #expect(try await Self.send(server, "GET", path, headers: owner).status == 404)
            #expect(try await Self.send(server, "DELETE", path, headers: owner).status == 404)
            let list = try await Self.send(server, "GET", "/chats?include_archived=true", headers: owner)
            #expect(!list.text.contains(session.id.uuidString))
        }
    }

    @MainActor
    @Test func truncateDropsTheTurnAndAfter() async throws {
        let owner = try Self.ownerKey()
        var turns = (0 ..< 4).map { ChatTurnData(role: $0 % 2 == 0 ? .user : .assistant, content: "t\($0)") }
        // A tool result after the last reply: stored, cut, but not counted.
        turns.append(ChatTurnData(role: .tool, content: "r", toolCallId: "call_1"))
        try await Self.withChat(turns: turns) { server, session, _ in
            let path = "/chats/\(session.id.uuidString)"
            let cut = try await Self.send(
                server,
                "POST",
                "\(path)/truncate",
                headers: owner,
                body: #"{"from_turn_id":"\#(turns[2].id.uuidString)"}"#
            )
            #expect(cut.status == 200, "\(cut.text)")
            let object = try cut.object()
            #expect(object["removed"] as? Int == 2)
            #expect((object["chat"] as? [String: Any])?["id"] as? String == session.id.uuidString)

            let detail = try await Self.send(server, "GET", path, headers: owner).object()
            let rows = try #require(detail["turns"] as? [[String: Any]])
            #expect(rows.compactMap { $0["text"] as? String } == ["t1", "t0"])
            let stored = try #require(await ChatSessionStore.loadAsync(id: session.id))
            #expect(stored.turns.map(\.content) == ["t0", "t1"])
        }
    }

    /// From the first turn on, the chat stays and its turns go, also from
    /// the store: a closed chat, then one open in a window.
    @MainActor
    @Test(arguments: [false, true])
    func truncatesFromTheFirstTurn(isOpen: Bool) async throws {
        let owner = try Self.ownerKey()
        try await Self.withChat { server, session, _ in
            let live = ChatSession()
            if isOpen {
                live.load(from: try #require(await ChatSessionStore.loadAsync(id: session.id)))
                LiveChatSessionRegistry.shared.register(live, id: session.id)
            }
            defer { LiveChatSessionRegistry.shared.unregister(id: session.id) }
            let path = "/chats/\(session.id.uuidString)"
            let cut = try await Self.send(
                server,
                "POST",
                "\(path)/truncate",
                headers: owner,
                body: #"{"from_turn_id":"\#(session.turns[0].id.uuidString)"}"#
            )
            #expect(cut.status == 200, "\(cut.text)")
            #expect(try cut.object()["removed"] as? Int == 2)
            #expect(live.turns.isEmpty)
            let detail = try await Self.send(server, "GET", path, headers: owner)
            #expect(detail.status == 200, "\(detail.text)")
            #expect((try detail.object()["turns"] as? [Any])?.isEmpty == true, "\(detail.text)")
            SyncConversationStore.shared.invalidateCaches()
            #expect(ConversationStores.current.loadSession(id: session.id)?.turns.map(\.content) == [])
        }
    }

    /// Refused by the store, the cut is reported and nothing goes: before,
    /// `200` with a `removed` count.
    @MainActor
    @Test func reportsATruncateTheStoreRefuses() async throws {
        let owner = try Self.ownerKey()
        try await Self.withChat { server, session, _ in
            let live = ChatSession()
            live.load(from: try #require(await ChatSessionStore.loadAsync(id: session.id)))
            for isOpen in [false, true] {
                if isOpen { LiveChatSessionRegistry.shared.register(live, id: session.id) }
                defer { LiveChatSessionRegistry.shared.unregister(id: session.id) }
                let refusing = LateStore(ConversationStores.current)
                refusing.refusesRemovals.withLock { $0 = true }
                let previous = ConversationStores._setForTesting(refusing)
                defer { ConversationStores._setForTesting(previous) }
                let cut = try await Self.send(
                    server,
                    "POST",
                    "/chats/\(session.id.uuidString)/truncate",
                    headers: owner,
                    body: #"{"from_turn_id":"\#(session.turns[0].id.uuidString)"}"#
                )
                #expect(cut.status == 500, "\(cut.text)")
                #expect(!cut.text.contains("removed"))
                #expect(live.turns.count == 2)
                #expect(previous.loadSession(id: session.id)?.turns.count == 2)
            }
        }
    }

    /// Delete and truncate wait for a reply in progress instead of
    /// stopping it or cutting under it.
    @MainActor
    @Test func refusesChangesWhileTheChatReplies() async throws {
        let owner = try Self.ownerKey()
        try await Self.withChat { server, session, _ in
            let live = ChatSession()
            live.load(from: try #require(await ChatSessionStore.loadAsync(id: session.id)))
            LiveChatSessionRegistry.shared.register(live, id: session.id)
            defer {
                LiveChatSessionRegistry.shared.unregister(id: session.id)
                live.isStreaming = false
            }
            live.isStreaming = true
            let path = "/chats/\(session.id.uuidString)"
            let deleted = try await Self.send(server, "DELETE", path, headers: owner)
            #expect(deleted.status == 409, "\(deleted.text)")
            let cut = try await Self.send(
                server,
                "POST",
                "\(path)/truncate",
                headers: owner,
                body: #"{"from_turn_id":"\#(session.turns[0].id.uuidString)"}"#
            )
            #expect(cut.status == 409, "\(cut.text)")
            #expect(live.turns.count == 2)
            #expect(await ChatSessionStore.loadAsync(id: session.id)?.turns.count == 2)

            // Once it finishes, the open copy is cut through its own path.
            live.isStreaming = false
            let after = try await Self.send(
                server,
                "POST",
                "\(path)/truncate",
                headers: owner,
                body: #"{"from_turn_id":"\#(session.turns[1].id.uuidString)"}"#
            )
            #expect(after.status == 200, "\(after.text)")
            #expect(try after.object()["removed"] as? Int == 1)
            #expect(live.turns.count == 1)
        }
    }

    /// The routes reach only chats `GET /chats` lists: not a raw inference
    /// record kept for the API log.
    @MainActor
    @Test func leavesUnlistedChatsAlone() async throws {
        let owner = try Self.ownerKey()
        try await Self.withChat { server, _, _ in
            let raw = ChatSessionData(
                title: "raw",
                turns: [ChatTurnData(role: .user, content: "x")],
                source: .http
            )
            #expect(raw.isRawInferenceRecord)
            try ConversationStores.current.saveSession(raw)
            for (method, path, body) in Self.everyRoute(raw.id) where path.hasPrefix("/chats/") {
                let result = try await Self.send(server, method, path, headers: owner, body: body)
                #expect(result.status == 404, "\(method) \(path): \(result.status) \(result.text)")
            }
            #expect(await ChatSessionStore.loadAsync(id: raw.id) != nil)
        }
    }

    @MainActor
    @Test func fullDetailIsOptIn() async throws {
        let owner = try Self.ownerKey()
        try await Self.withChat(turns: ChatsAPIParsingTests.richSession().turns) { server, session, _ in
            let path = "/chats/\(session.id.uuidString)"
            let plain = try await Self.send(server, "GET", path, headers: owner)
            #expect(plain.status == 200, "\(plain.text)")
            for marker in ["THINKING-MARKER", "ARGS-MARKER", "OUTPUT-MARKER", "DOC-MARKER"] {
                #expect(!plain.text.contains(marker), "default leaked \(marker)")
            }
            let full = try await Self.send(server, "GET", "\(path)?detail=full", headers: owner)
            #expect(full.status == 200, "\(full.text)")
            for marker in ["THINKING-MARKER", "ARGS-MARKER", "OUTPUT-MARKER", "DOC-MARKER"] {
                #expect(full.text.contains(marker), "full is missing \(marker)")
            }
        }
    }

    @MainActor
    @Test func contextIsTheSyncRecord() async throws {
        let owner = try Self.ownerKey()
        try await Self.withChat { server, session, _ in
            let result = try await Self.send(server, "GET", "/chats/\(session.id.uuidString)/context", headers: owner)
            #expect(result.status == 200, "\(result.text)")
            let object = try result.object()
            #expect(Set(object.keys).isSuperset(of: ["v", "usage", "agentId", "updatedMs"]))
            #expect(object["v"] as? Int == 1)
            #expect(object["agentId"] as? String == Agent.defaultId.uuidString.lowercased())
            let usage = try #require(object["usage"] as? [String: Any])
            #expect(usage["tokens"] is Int)
            #expect(usage["near_limit"] is Bool)
        }
    }
}
