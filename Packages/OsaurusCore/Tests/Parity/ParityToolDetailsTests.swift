// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

/// Frames of tool calls, as CLI 2.1.356 wrote them in a recorded run.
enum ToolFrames {
    static func json(_ object: Any) -> String { ChatEventHub.json(object) }

    static func start(_ id: String, _ name: String) -> String {
        json([
            "type": "stream_event", "parent_tool_use_id": NSNull(),
            "event": [
                "type": "content_block_start", "index": 0,
                "content_block": ["type": "tool_use", "id": id, "name": name, "input": [String: Any]()],
            ],
        ])
    }

    static func delta(_ part: String) -> String {
        json([
            "type": "stream_event", "parent_tool_use_id": NSNull(),
            "event": [
                "type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": part],
            ],
        ])
    }

    static func use(_ id: String, _ name: String, _ input: [String: Any], parent: String? = nil) -> String {
        json([
            "type": "assistant", "parent_tool_use_id": parent as Any? ?? NSNull(),
            "message": ["content": [["type": "tool_use", "id": id, "name": name, "input": input]]],
        ])
    }

    static func result(
        _ id: String,
        _ content: Any,
        structured: Any? = nil,
        isError: Bool = false,
        parent: String? = nil
    ) -> String {
        json([
            "type": "user", "parent_tool_use_id": parent as Any? ?? NSNull(),
            "message": [
                "role": "user",
                "content": [["type": "tool_result", "tool_use_id": id, "content": content, "is_error": isError]],
            ],
            "tool_use_result": structured ?? NSNull(),
        ])
    }

    static func patch(_ lines: [String], at line: Int = 1) -> [[String: Any]] {
        [
            [
                "oldStart": line, "oldLines": lines.count { !$0.hasPrefix("+") },
                "newStart": line, "newLines": lines.count { !$0.hasPrefix("-") }, "lines": lines,
            ]
        ]
    }

    static func edit(_ path: String, _ old: String, _ new: String) -> [String: Any] {
        [
            "filePath": path, "oldString": old, "newString": new, "originalFile": "alpha\n\(old)\ngamma\n",
            "structuredPatch": patch([" alpha", "-\(old)", "+\(new)", " gamma"]), "replaceAll": false,
        ]
    }

    static let end =
        #"{"type":"result","subtype":"success","is_error":false,"result":"","stop_reason":"end_turn","usage":{"output_tokens":5}}"#
}

@Suite("Parity tool frames")
struct ParityToolFrameTests {
    private func decode(_ lines: String...) -> [HarnessEvent] {
        HarnessFixtures.decodeAll(ClaudeCodeHarnessCodec(runtimeName: "Claude"), lines).events
    }

    private func results(_ events: [HarnessEvent]) -> [HarnessToolResult] {
        events.compactMap { if case .toolResult(let result) = $0 { result } else { nil } }
    }

    @Test func anEditComesWithItsArgumentsAndDiff() throws {
        let input = ["file_path": "/w/a.txt", "old_string": "beta", "new_string": "BETA"]
        let events = decode(
            ToolFrames.start("t1", "Edit"),
            ToolFrames.delta(#"{"file_path":"/w/a"#),
            ToolFrames.use("t1", "Edit", input),
            ToolFrames.result("t1", "updated", structured: ToolFrames.edit("/w/a.txt", "beta", "BETA"))
        )
        // Nothing of a delta, which could hold half a secret.
        #expect(events.count == 4)
        guard case .toolArguments("t1", "Edit", let json) = events[1] else {
            Issue.record("no arguments: \(events)")
            return
        }
        #expect(try JSONSerialization.jsonObject(with: json) as? [String: String] == input)
        let result = try #require(results(events).first)
        #expect(result.output == "updated" && !result.isError)
        let diff = "@@ -1,3 +1,3 @@\n alpha\n-beta\n+BETA\n gamma"
        #expect(result.changes == [.init(path: "/w/a.txt", isNew: false, added: 1, removed: 1, diff: diff)])
        #expect(events.last == .toolFinished(callId: "t1", name: "Edit", isError: false))
    }

    @Test func aNewFileIsAllNewLines() throws {
        let structured: [String: Any] = [
            "type": "create", "filePath": "/w/a", "content": "one\ntwo\n", "structuredPatch": [Any](),
            "originalFile": NSNull(),
        ]
        let events = decode(ToolFrames.start("t", "Write"), ToolFrames.result("t", "ok", structured: structured))
        let change = try #require(results(events).first?.changes.first)
        #expect(change == .init(path: "/w/a", isNew: true, added: 2, removed: 0, diff: "@@ -0,0 +1,2 @@\n+one\n+two"))
    }

    @Test func withoutTheStructuredOutputOnlyThePathIsKnown() throws {
        let events = decode(
            ToolFrames.start("t", "NotebookEdit"),
            ToolFrames.use("t", "NotebookEdit", ["notebook_path": "/w/n.ipynb", "new_source": "x"]),
            ToolFrames.result("t", "ok")
        )
        #expect(results(events).first?.changes == [.init(path: "/w/n.ipynb", isNew: false)])
        let failed = decode(
            ToolFrames.start("t", "Edit"),
            ToolFrames.use("t", "Edit", ["file_path": "/w/a"]),
            ToolFrames.result("t", "no such text", isError: true)
        )
        #expect(results(failed).first?.changes == [] && results(failed).first?.output == "no such text")
    }

    @Test func aReadKeepsOnlyItsSizeAndAPictureNothing() {
        func read(_ content: Any, _ structured: Any?) -> String? {
            let events = decode(
                ToolFrames.start("t", "Read"),
                ToolFrames.result("t", content, structured: structured)
            )
            return results(events).first?.output
        }
        #expect(
            read("1\tsecret", ["type": "text", "file": ["numLines": 120, "content": "secret"]]) == "Read 120 lines"
        )
        #expect(read("1\tsecret", nil) == "Read the file")
        let picture: [Any] = [["type": "image", "source": ["data": "AAAA"]]]
        #expect(read(picture, nil) == "[image]")
        let events = decode(ToolFrames.start("t", "mcp__x__shot"), ToolFrames.result("t", picture))
        #expect(results(events).first?.output == "[image]")
    }

    @Test func whatASubagentDoesIsLeftOut() {
        let events = decode(
            ToolFrames.use("s1", "Bash", ["command": "echo sub"], parent: "agent1"),
            ToolFrames.result("s1", "sub", parent: "agent1")
        )
        #expect(events == [.toolFinished(callId: "s1", name: "", isError: false)], "as before")
    }
}

@MainActor
@Suite("Parity tool details", .serialized)
struct ParityToolDetailsTests {
    private typealias Traces = ChatToolTraces

    private nonisolated static let value = "correct-horse-battery"
    private static let secrets: @Sendable () -> ToolSecrets = { ToolSecrets(values: ["DB": value]) }

    private static func arguments(_ object: [String: Any]) -> Data { Data(ToolFrames.json(object).utf8) }

    private static func filesOnDisk() -> [URL] {
        let all = try? FileManager.default.contentsOfDirectory(at: Traces.folder, includingPropertiesForKeys: nil)
        return (all ?? []).sorted { $0.path < $1.path }
    }

    /// Everything under the app's folder, as text.
    private static func disk() -> String {
        let all = FileManager.default.enumerator(at: OsaurusPaths.root(), includingPropertiesForKeys: nil)
        return (all?.compactMap { $0 as? URL } ?? []).compactMap { try? Data(contentsOf: $0) }
            .map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
    }

    /// The files of tool details, as text.
    private static func folderText() -> String {
        filesOnDisk().compactMap { try? Data(contentsOf: $0) }.map { String(decoding: $0, as: UTF8.self) }.joined()
    }

    private static func isClean(_ text: String) -> Bool {
        let raw = [value, FakeKeys.github, FakeKeys.aws, "MIIEvQ", String(FakeKeys.github.prefix(12))]
        return !raw.contains(where: text.contains)
    }

    /// A stored chat with one reply.
    private static func chat(calls: [ToolCall]? = nil) throws -> (chat: ChatSessionData, key: Traces.Key) {
        try ConversationStores.current.open()
        var reply = ChatTurnData(role: .assistant, content: "done")
        reply.toolCalls = calls
        let chat = ChatSessionData(title: "Trip", turns: [ChatTurnData(role: .user, content: "go"), reply])
        ChatSessionsManager.shared.save(chat)
        return (chat, .init(chat: chat.id, turn: reply.id))
    }

    private static func get(_ chat: UUID, full: Bool = true) async throws -> (turn: [String: Any], text: String) {
        let query = full ? ["detail": "full"] : [:]
        let reply = await ChatsAPI.respond(to: .detail(chat), query: query, body: Data())
        let turns = try #require(PhoneChat.Answer(reply).object["turns"] as? [[String: Any]])
        let turn = try #require(turns.first { $0["role"] as? String == "assistant" })
        return (turn, String(decoding: reply.body, as: UTF8.self))
    }

    private static func page(_ key: Traces.Key, _ query: [String: String] = [:]) async -> PhoneChat.Answer {
        let path = "/chats/\(key.chat.uuidString)/turns/\(key.turn.uuidString)/tool_calls"
        guard case .success(.feature(let route, let ids)) = ChatsAPI.route(method: .GET, path: path) else {
            return PhoneChat.Answer(.notFound("no route"))
        }
        return PhoneChat.Answer(await route.handle(ParityRequest(ids: ids, query: query)))
    }

    private static func calls(_ object: [String: Any]) -> [[String: Any]] {
        object["tool_calls"] as? [[String: Any]] ?? []
    }

    // MARK: - Secrets

    /// A key in a command, an edit and a result.
    @Test(arguments: [StorageEncryptionMode.plaintext, .encrypted])
    func secretsAreMaskedOnDiskAndInEveryAnswer(_ mode: StorageEncryptionMode) async throws {
        try await ChatHistoryTestStorage.run {
            try StorageEncryptionPolicy.shared.setDesiredMode(mode)
            defer { try? StorageEncryptionPolicy.shared.setDesiredMode(.plaintext) }
            let (chat, key) = try Self.chat()
            let traces = Traces.shared
            traces.begin(key, folder: URL(fileURLWithPath: "/w"), secrets: Self.secrets)
            let command = "GH=\(FakeKeys.github) deploy --with \(Self.value)"
            traces.started("bash", name: "Bash", in: key)
            traces.arguments(Self.arguments(["command": command]), of: "bash", name: "Bash", in: key)
            traces.result(.init(callId: "bash", isError: false, output: "\(FakeKeys.pem)\nid \(FakeKeys.aws)"), in: key)
            traces.started("edit", name: "Edit", in: key)
            let edit = ["file_path": "/w/app/.env", "old_string": "a", "new_string": "DB=\(Self.value)"]
            traces.arguments(Self.arguments(edit), of: "edit", name: "Edit", in: key)
            let diff = "@@ -1,1 +1,1 @@\n-a\n+DB=\(Self.value) \(FakeKeys.github)"
            let change = HarnessToolResult.FileChange(
                path: "/w/app/.env",
                isNew: false,
                added: 1,
                removed: 1,
                diff: diff
            )
            traces.result(.init(callId: "edit", isError: false, output: "ok", changes: [change]), in: key)

            // While it is written, and when it is over.
            for isOver in [false, true] {
                if isOver { traces.end(key.chat) }
                await traces.drainForTesting()
                let live = try #require(isOver ? ChatToolTraces.Live() : traces.current(key))
                #expect(Self.isClean("\(live.calls)"))
                let (turn, text) = try await Self.get(chat.id)
                let calls = Self.calls(turn)
                #expect(calls.map { $0["name"] as? String } == ["Bash", "Edit"])
                #expect(Self.isClean(text) && text.contains("[REDACTED:DB]") && text.contains("[REDACTED:github]"))
                #expect((calls[0]["output"] as? String)?.hasPrefix("[REDACTED:private_key]") == true)
                let changes = try #require(calls[1]["changes"] as? [[String: Any]])
                #expect(changes[0]["path"] as? String == "app/.env" && changes[0]["kind"] as? String == "modified")
                let page = await Self.page(key)
                #expect(page.status == 200 && Self.isClean(String(decoding: page.body, as: UTF8.self)))
                #expect(Self.calls(page.object).count == 2)
            }
            #expect(Self.isClean(Self.disk()))
            let file = try #require(Self.filesOnDisk().first)
            #expect(Self.filesOnDisk().count == 1 && (file.pathExtension == "osec") == (mode == .encrypted))
            func permissions(_ url: URL) throws -> Int? {
                try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            }
            #expect(try permissions(file) == 0o600 && permissions(Traces.folder) == 0o700)
            if mode == .encrypted { #expect(!Self.disk().contains("deploy")) }
        }
    }

    @Test func aSecretStoredDuringTheReplyIsMaskedToo() async throws {
        try await ChatHistoryTestStorage.run {
            let (_, key) = try Self.chat()
            let known = LockedBox(ToolSecrets())
            let traces = Traces()
            traces.begin(key, folder: nil, secrets: { known.value })
            // Cut in the middle of it, with more JSON behind.
            let half = String(repeating: "x", count: Traces.maxArgumentBytes - 10) + Self.value
            traces.arguments(Self.arguments(["command": half, "z": 1]), of: "a", name: "Bash", in: key)
            traces.result(.init(callId: "a", isError: false, output: "it is \(Self.value)"), in: key)
            await traces.drainForTesting()
            #expect(traces.current(key)?.call("a")?.details.arguments?.contains("correct-ho") == true)
            known.value = ToolSecrets(values: ["NEW": Self.value])
            traces.end(key.chat)
            await traces.drainForTesting()
            #expect(Self.isClean(Self.disk()) && !Self.disk().contains("correct-ho"))
            // One stored later still is masked when it is read.
            let mask = ToolDetailMask(secrets: ["IT": "it is "])
            let read = await traces.calls(in: key.chat, turns: [key.turn], detailed: 0 ..< 9, mask: mask)
            #expect(read[key.turn]?.first?.details.output == "[REDACTED:IT][REDACTED:NEW]")
        }
    }

    /// The Keychain says nothing while the Mac is locked: no text is kept,
    /// and none is shown.
    @Test func whileASecretCannotBeReadOnlyTheNameIsKept() async throws {
        try await ChatHistoryTestStorage.run {
            let native = ToolCall(id: "n", type: "function", function: .init(name: "shell", arguments: Self.value))
            var (chat, key) = try Self.chat(calls: [native])
            chat.turns[1].toolResults = ["n": "it is \(Self.value)"]
            chat.turns[1].thinking = "is it \(Self.value)?"
            // Other suites leave made up keys with the default agent.
            let agent = UUID()
            chat.agentId = agent
            ChatSessionsManager.shared.save(chat)
            let store = CredentialStore.makeIsolated()
            try await CredentialStore.$taskLocalStore.withValue(store) {
                _ = store.save(
                    "PLAIN",
                    scope: .agent(agent),
                    value: Self.value,
                    exposeToSandbox: true,
                    origin: .user,
                    countsInTelemetry: false
                )
                let read: @Sendable () -> ToolSecrets = { ToolSecrets.read(agentId: agent, store: store) }
                #expect(read() == ToolSecrets(values: ["PLAIN": Self.value]))
                store._reloadFromDiskForTesting()
                store.failsSecretReadsForTesting = true
                #expect(read() == ToolSecrets(isComplete: false))

                let traces = Traces.shared
                traces.begin(key, folder: nil, secrets: read)
                traces.started("a", name: "Edit", in: key)
                traces.arguments(Self.arguments(["command": Self.value]), of: "a", name: "Edit", in: key)
                let change = HarnessToolResult.FileChange(
                    path: "/a",
                    isNew: true,
                    added: 1,
                    removed: 0,
                    diff: Self.value
                )
                traces.result(.init(callId: "a", isError: false, output: Self.value, changes: [change]), in: key)
                await traces.drainForTesting()
                #expect(traces.current(key)?.call("a")?.details == .hidden)
                traces.end(key.chat)
                await traces.drainForTesting()

                func check(_ call: [String: Any]) {
                    #expect(call["arguments"] is NSNull && call["output"] is NSNull && call["changes"] == nil)
                    #expect(call["truncated"] as? Bool == true && call["status"] as? String == "ok")
                }
                #expect(Self.isClean(Self.folderText()))
                // Nothing is sent in full; the plain read has no texts of tools.
                let reply = await ChatsAPI.respond(to: .detail(chat.id), query: ["detail": "full"], body: Data())
                for answer in [PhoneChat.Answer(reply), await Self.page(key)] {
                    #expect(answer.status == 503 && answer.code == "secrets_unreadable")
                }
                let (plain, text) = try await Self.get(chat.id, full: false)
                #expect(Self.calls(plain).count == 2 && Self.isClean(text))

                // Unlocked: what is stored is shown, what wasn't kept is gone.
                store.failsSecretReadsForTesting = false
                let (open, later) = try await Self.get(chat.id)
                #expect(Self.calls(open).first?["output"] as? String == "it is [REDACTED:PLAIN]" && Self.isClean(later))
                #expect(open["thinking"] as? String == "is it [REDACTED:PLAIN]?")
                let call = try #require(Self.calls(open).last)
                #expect(call["arguments"] is NSNull && call["output"] is NSNull && call["changes"] == nil)
                #expect(call["truncated"] as? Bool == true && call["status"] as? String == "ok")
                #expect(call["duration_ms"] is Int)
            }
        }
    }

    /// No save says so when a chat is emptied: it changes nothing without turns.
    @Test func detailsGoWithTheMessagesWhenAChatIsEmptied() async throws {
        try await ChatHistoryTestStorage.run {
            let (chat, key) = try Self.chat()
            let traces = Traces.shared
            traces.begin(key, folder: nil, secrets: Self.secrets)
            traces.started("a", name: "Bash", in: key)
            traces.result(.init(callId: "a", isError: false, output: "done"), in: key)
            traces.end(key.chat)
            await traces.drainForTesting()
            #expect(Self.filesOnDisk().count == 1)
            #expect(try ChatSessionStore.removeTurns(Set(chat.turns.map(\.id)), from: chat.id) == 0)
            await traces.drainForTesting()
            #expect(Self.filesOnDisk().isEmpty)
        }
    }

    /// What was masked and kept in memory is not written once a secret can't
    /// be read.
    @Test func aSecretThatCannotBeReadAtTheEndKeepsTheDetailsOffTheDisk() async throws {
        try await ChatHistoryTestStorage.run {
            let (_, key) = try Self.chat()
            let known = LockedBox(ToolSecrets(values: ["DB": Self.value]))
            let traces = Traces()
            traces.begin(key, folder: nil, secrets: { known.value })
            traces.started("a", name: "Bash", in: key)
            traces.result(.init(callId: "a", isError: false, output: "ordinary"), in: key)
            await traces.drainForTesting()
            known.value = ToolSecrets(isComplete: false)
            traces.end(key.chat)
            let saved = await traces.calls(in: key.chat, turns: [key.turn], detailed: 0 ..< 9)
            #expect(saved[key.turn]?.first?.details == .hidden && saved[key.turn]?.first?.status == .ok)
        }
    }

    @Test func ofARemoteAgentsToolsOnlyTheNameAndStatusAreKept() async throws {
        try await ChatHistoryTestStorage.run {
            let (chat, key) = try Self.chat()
            for (phase, id, isError) in [("started", "a", false), ("completed", "a", true), ("started", "b", false)] {
                let trace = StreamingAgentToolHint.Trace(
                    phase: phase,
                    name: "file_read",
                    callId: id,
                    isError: isError,
                    endRun: false
                )
                Traces.shared.note(trace, as: id, in: key)
            }
            Traces.shared.end(key.chat)
            let (turn, _) = try await Self.get(chat.id)
            let calls = Self.calls(turn)
            #expect(calls.map { $0["status"] as? String } == ["error", "pending"])
            #expect(calls.allSatisfy { $0["name"] as? String == "file_read" && $0["arguments"] is NSNull })
        }
    }

    // MARK: - Sizes

    @Test func aVeryLargeResultIsCut() async throws {
        try await ChatHistoryTestStorage.run {
            let (chat, key) = try Self.chat()
            let traces = Traces.shared
            traces.begin(key, folder: nil, secrets: Self.secrets)
            // The value straddles the cap.
            let output =
                String(repeating: "x", count: Traces.maxOutputBytes - 9) + Self.value
                + String(repeating: "\u{1F9A5}", count: 2_000_000)
            traces.started("a", name: "Write", in: key)
            traces.arguments(
                Self.arguments(["file_path": "/a", "content": output]),
                of: "a",
                name: "Write",
                in: key
            )
            let change = HarnessToolResult.FileChange(path: "/a", isNew: true, added: 1, removed: 0, diff: output)
            traces.result(.init(callId: "a", isError: false, output: output, changes: [change]), in: key)
            traces.end(key.chat)
            let (turn, _) = try await Self.get(chat.id)
            let call = try #require(Self.calls(turn).first)
            #expect(call["truncated"] as? Bool == true)
            #expect((call["output"] as? String)?.utf8.count ?? 0 <= Traces.maxOutputBytes)
            #expect((call["output"] as? String)?.contains("correct") == false)
            // Still JSON: only the long text in it was cut.
            let arguments = try #require(call["arguments"] as? String)
            let fields = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: String]
            #expect(fields?["file_path"] == "/a" && fields?["content"]?.utf8.count == Traces.maxArgumentBytes)
            let cut = try #require((call["changes"] as? [[String: Any]])?.first)
            #expect(cut["truncated"] as? Bool == true)
            #expect((cut["diff"] as? String)?.utf8.count == Traces.maxDiffBytes)
        }
    }

    @Test func thousandsOfCallsInOneTurn() async throws {
        try await ChatHistoryTestStorage.run {
            let native = ToolCall(id: "n", type: "function", function: .init(name: "todo", arguments: "{}"))
            let (chat, key) = try Self.chat(calls: [native])
            let traces = Traces.shared
            traces.begin(key, folder: nil, secrets: Self.secrets)
            let count = 5_000
            for index in 0 ..< count {
                let id = "c\(index)"
                traces.started(id, name: "Bash", in: key)
                traces.arguments(Self.arguments(["command": "echo \(index)"]), of: id, name: "Bash", in: key)
                traces.result(.init(callId: id, isError: index % 2 == 1, output: "\(index)"), in: key)
            }
            traces.end(key.chat)
            await traces.drainForTesting()

            let (turn, _) = try await Self.get(chat.id)
            #expect(turn["tool_calls_total"] as? Int == count + 1 && turn["truncated"] as? Bool == true)
            #expect(Self.calls(turn).count == 50)
            #expect(Self.calls(turn).prefix(2).map { $0["id"] as? String } == ["n", "c0"])
            let (plain, _) = try await Self.get(chat.id, full: false)
            #expect(Self.calls(plain).count == count + 1 && plain["tool_calls_total"] as? Int == count + 1)
            #expect(Self.calls(plain).allSatisfy { Set($0.keys) == ["id", "name", "status"] })

            // Read on where `detail=full` stopped.
            let next = await Self.page(key, ["offset": "50"])
            #expect(Self.calls(next.object).map { $0["id"] as? String } == (49 ..< 99).map { "c\($0)" })
            #expect(Self.calls(next.object).first?["output"] as? String == "49")
            #expect(next.object["tool_calls_total"] as? Int == count + 1)
            let late = await Self.page(key, ["offset": "501", "limit": "1"])
            let call = try #require(Self.calls(late.object).first)
            #expect(call["id"] as? String == "c500" && call["status"] as? String == "ok")
            #expect(call["arguments"] is NSNull && call["output"] is NSNull && call["truncated"] as? Bool == true)
            #expect(call["duration_ms"] is Int)
            #expect(Self.calls(await Self.page(key, ["offset": "99999"]).object).isEmpty)
        }
    }

    @Test func namesAndIdsAreCut() async throws {
        try await ChatHistoryTestStorage.run {
            let (_, key) = try Self.chat()
            let long = String(repeating: "n", count: 1_000_000)
            Traces.shared.begin(key, folder: nil, secrets: Self.secrets)
            Traces.shared.started(long, name: long, in: key)
            Traces.shared.finished(long, name: long, isError: false, in: key)
            Traces.shared.end(key.chat)
            let calls = await Traces.shared.calls(in: key.chat, turns: [key.turn])[key.turn]
            #expect(calls?.count == 1 && calls?.first?.status == .ok)
            #expect(calls?.first?.name.utf8.count == Traces.maxNameBytes && Self.folderText().utf8.count < 2_000)
        }
    }

    @Test func aTurnKeepsAtMostTwoMegabytes() async throws {
        try await ChatHistoryTestStorage.run {
            let (_, key) = try Self.chat()
            let traces = Traces()
            traces.begin(key, folder: nil, secrets: Self.secrets)
            for index in 0 ..< 60 {
                traces.started("c\(index)", name: "Bash", in: key)
                let output = String(repeating: "x", count: Traces.maxOutputBytes)
                traces.result(.init(callId: "c\(index)", isError: false, output: output), in: key)
            }
            await traces.drainForTesting()
            let calls = try #require(traces.current(key)?.calls)
            #expect(calls.reduce(0) { $0 + $1.details.size } == Traces.maxTurnBytes)
            #expect(calls.count == 60 && calls.allSatisfy { $0.status == .ok })
            #expect(calls.last?.details == .init(truncated: true))
        }
    }

    @Test func theOldestTurnsGoWhenTheDiskShareIsFull() async throws {
        try await ChatHistoryTestStorage.run {
            let traces = Traces(maxDiskBytes: 5_000)
            let keys = (0 ..< 4).map { _ in Traces.Key(chat: UUID(), turn: UUID()) }
            for key in keys {
                traces.begin(key, folder: nil, secrets: Self.secrets)
                traces.started("a", name: "Bash", in: key)
                traces.result(.init(callId: "a", isError: false, output: String(repeating: "x", count: 2_000)), in: key)
                traces.end(key.chat)
                await traces.drainForTesting()
            }
            var kept: [Bool] = []
            for key in keys { kept.append(await traces.hasAny(in: key.chat)) }
            #expect(kept == [false, false, true, true] && Self.filesOnDisk().count == 2)
        }
    }

    // MARK: - Lifetime

    /// The app goes in the middle of a turn. No saved transcript has the turn
    /// then, so nothing of it may be on the disk, and the chat goes on.
    @Test func anExitInTheMiddleOfATurnLeavesNothing() async throws {
        try await ChatHistoryTestStorage.run {
            try ConversationStores.current.open()
            var chat = ChatSessionData(title: "Trip", turns: [ChatTurnData(role: .user, content: "go")])
            ChatSessionsManager.shared.save(chat)
            let key = Traces.Key(chat: chat.id, turn: UUID())
            let before = Traces()
            before.begin(key, folder: nil, secrets: Self.secrets)
            before.started("a", name: "Bash", in: key)
            before.result(.init(callId: "a", isError: false, output: "a.txt"), in: key)
            await before.drainForTesting()
            #expect(before.current(key)?.calls.count == 1 && Self.filesOnDisk().isEmpty)

            // A new launch: no such turn, and the next reply is kept.
            #expect(await Self.page(key).code == "turn_not_found")
            let reply = ChatTurnData(role: .assistant, content: "done")
            chat.turns.append(reply)
            let (after, next) = (Traces(), Traces.Key(chat: chat.id, turn: reply.id))
            after.begin(next, folder: nil, secrets: Self.secrets)
            after.started("b", name: "Bash", in: next)
            ChatSessionsManager.shared.save(chat)
            after.end(chat.id)
            await after.drainForTesting()
            // Stopped in the middle of the call.
            #expect(Self.calls(await Self.page(next).object).map { $0["status"] as? String } == ["pending"])
        }
    }

    /// Masking that takes long, or a Keychain that doesn't answer, holds up
    /// neither the end of a reply nor who reads the chat.
    @Test func nobodyWaitsLongForSlowDetails() async throws {
        try await ChatHistoryTestStorage.run {
            let (_, key) = try Self.chat()
            let gate = DispatchSemaphore(value: 0)
            let traces = Traces()
            traces.begin(key, folder: nil) {
                gate.wait()
                gate.signal()
                return ToolSecrets(values: ["DB": Self.value])
            }
            traces.started("a", name: "Bash", in: key)
            traces.result(.init(callId: "a", isError: false, output: Self.value), in: key)
            let time = await ContinuousClock().measure {
                await traces.settle(within: .milliseconds(200))
                let calls = await traces.calls(in: key.chat, turns: [key.turn], detailed: 0 ..< 9)
                #expect(calls[key.turn]?.first?.status == .pending)
            }
            #expect(time < .seconds(20) && Self.filesOnDisk().isEmpty)
            traces.end(key.chat)
            gate.signal()
            // Kept afterwards.
            await traces.drainForTesting()
            let calls = await Traces().calls(in: key.chat, turns: [key.turn], detailed: 0 ..< 9)
            #expect(calls[key.turn]?.first?.details.output == "[REDACTED:DB]")
        }
    }

    /// The storage key is being replaced when a reply ends.
    @Test func aChangeOfTheStorageKeyIsWaitedForWithoutHoldingAnyone() async throws {
        try await ChatHistoryTestStorage.run {
            let (_, key) = try Self.chat()
            let traces = Traces(retryInterval: 0.05)
            traces.begin(key, folder: nil, secrets: Self.secrets)
            traces.started("a", name: "Bash", in: key)
            StorageMutationGate.shared.beginMutating()
            traces.end(key.chat)
            await traces.drainForTesting()
            let isWaiting = traces.current(key) != nil && Self.filesOnDisk().isEmpty
            StorageMutationGate.shared.endMutating()
            #expect(isWaiting)
            try await waitUntil { traces.current(key) == nil }
            #expect(Self.filesOnDisk().count == 1)
        }
    }

    @Test func whatAQuitLeftOfDeletedChatsGoes() async throws {
        try await ChatHistoryTestStorage.run {
            let traces = Traces()
            let (_, kept) = try Self.chat()
            let gone = Traces.Key(chat: UUID(), turn: UUID())
            for key in [kept, gone] {
                traces.begin(key, folder: nil, secrets: Self.secrets)
                traces.started("a", name: "Bash", in: key)
                traces.end(key.chat)
            }
            await traces.drainForTesting()
            let next = Traces()
            let chats = try #require(SyncConversationStore.shared.existingSessionIds())
            #expect(chats.contains(kept.chat))
            // Written after the chats were listed: not judged by that list.
            next.removeLeftovers(besides: chats, before: .distantPast)
            #expect(await next.hasAny(in: gone.chat))
            next.removeLeftovers(besides: chats, before: Date().addingTimeInterval(60))
            let (hasKept, hasGone) = (await next.hasAny(in: kept.chat), await next.hasAny(in: gone.chat))
            #expect(hasKept && !hasGone && Self.filesOnDisk().count == 1)
        }
    }

    @Test func goesWithItsTurnOrChat() async throws {
        try await ChatHistoryTestStorage.run {
            let (first, second) = (
                ChatTurnData(role: .assistant, content: "1"), ChatTurnData(role: .assistant, content: "2")
            )
            var chat = ChatSessionData(title: "Trip", turns: [first, second])
            let traces = Traces.shared
            for turn in [first, second] {
                let key = Traces.Key(chat: chat.id, turn: turn.id)
                traces.begin(key, folder: nil, secrets: Self.secrets)
                traces.started("a", name: "Bash", in: key)
                traces.end(chat.id)
            }
            func kept() async -> Set<UUID> {
                Set(await traces.calls(in: chat.id, turns: [first.id, second.id]).keys)
            }
            // The transcript doesn't have the second reply yet: it stays.
            chat.turns = [first]
            ChatSessionsManager.shared.saveAsync(chat)
            #expect(await kept() == [first.id, second.id])
            chat.turns = [first, second]
            ChatSessionsManager.shared.save(chat)
            #expect(await kept() == [first.id, second.id])
            chat.turns = [first]
            ChatSessionsManager.shared.saveAsync(chat)
            #expect(await kept() == [first.id] && Self.filesOnDisk().count == 1)

            // Another chat's save changes nothing here.
            ChatSessionsManager.shared.save(ChatSessionData(title: "Other", turns: [second]))
            #expect(await kept() == [first.id])
            ChatSessionsManager.shared.delete(id: chat.id)
            #expect(await kept().isEmpty && Self.filesOnDisk().isEmpty)

            // What a stopped reply still says after that makes nothing new.
            traces.started("late", name: "Bash", in: .init(chat: chat.id, turn: first.id))
            traces.end(chat.id)
            await traces.drainForTesting()
            #expect(Self.filesOnDisk().isEmpty)
        }
    }

    /// What a Release build does until the features are released.
    @Test func whileItIsNotReleasedNothingIsKeptOrShown() async throws {
        #expect(!ChatToolDetailsFeature.isOn(in: ParityFeatures.available(released: false)))
        #expect(ChatToolDetailsFeature.isOn(in: ParityFeatures.available(released: true)))
        try await ChatHistoryTestStorage.run {
            let native = ToolCall(id: "n", type: "function", function: .init(name: "todo", arguments: "{}"))
            let (chat, key) = try Self.chat(calls: [native])
            @MainActor func write(_ traces: Traces) async {
                traces.begin(key, folder: nil, secrets: Self.secrets)
                traces.started("a", name: "Bash", in: key)
                traces.result(.init(callId: "a", isError: false, output: "x"), in: key)
                let trace = StreamingAgentToolHint.Trace(
                    phase: "started",
                    name: "read",
                    callId: "b",
                    isError: false,
                    endRun: false
                )
                traces.note(trace, as: "b", in: key)
                await traces.drainForTesting()
            }
            let off = Traces(isOn: { false })
            await write(off)
            #expect(off.current(key) == nil)
            off.end(key.chat)
            await off.drainForTesting()
            #expect(Self.filesOnDisk().isEmpty)

            // Kept by an earlier build: not shown, and gone with the chat.
            let on = Traces()
            await write(on)
            on.end(key.chat)
            await on.drainForTesting()
            #expect(Self.filesOnDisk().count == 1)
            #expect(await off.calls(in: key.chat, turns: [key.turn]).isEmpty)
            try await withParityTable([]) {
                let (turn, _) = try await Self.get(chat.id)
                #expect(turn["tool_calls_total"] == nil && Self.calls(turn).count == 1)
                #expect(
                    Set(try #require(Self.calls(turn).first).keys) == [
                        "id", "name", "status", "arguments", "output", "truncated",
                    ]
                )
            }
            off.chatDeleted(key.chat)
            await off.drainForTesting()
            #expect(Self.filesOnDisk().isEmpty)
        }
    }

    @Test func isConvertedWithTheRestOfTheHistory() {
        let folder = Traces.folder.standardizedFileURL.path
        #expect(StorageDatabaseCatalog.policyAwareDirectories().contains { $0.url.standardizedFileURL.path == folder })
    }

    // MARK: - The route

    @Test func refusesWhatItCannotRead() async throws {
        try await ChatHistoryTestStorage.run {
            let (_, key) = try Self.chat()
            for query in [
                ["offset": "-1"], ["offset": "100000"], ["offset": ""], ["offset": "+1"], ["offset": "x"],
                ["limit": "0"],
                ["limit": "51"], ["limit": "1.5"],
            ] {
                let answer = await Self.page(key, query)
                #expect(answer.status == 400 && answer.code == "invalid_request", "\(query)")
            }
            let empty = await Self.page(key, ["after": "ignored"])
            #expect(empty.status == 200 && Self.calls(empty.object).isEmpty)
            #expect(empty.object["tool_calls_total"] as? Int == 0)
            let unknown = await Self.page(.init(chat: key.chat, turn: UUID()))
            #expect(unknown.status == 404 && unknown.code == "turn_not_found")
            #expect(await Self.page(.init(chat: UUID(), turn: key.turn)).code == "chat_not_found")
            #expect(HTTPHandler.connectFeatures.contains("chat_tool_details"))
        }
    }

    @Test func nativeCallsHaveTheirDurationAndAreMaskedAlike() async throws {
        try await ChatHistoryTestStorage.run {
            let arguments = ToolFrames.json(["command": "x \(FakeKeys.github)"])
            let call = ToolCall(id: "n", type: "function", function: .init(name: "shell_run", arguments: arguments))
            var (chat, key) = try Self.chat(calls: [call])
            chat.turns[1].toolResults = ["n": "id \(FakeKeys.aws)"]
            chat.turns[1].toolCallDurations = ["n": 1.25]
            ChatSessionsManager.shared.save(chat)
            let (turn, text) = try await Self.get(chat.id)
            #expect(Self.isClean(text) && Self.calls(turn).first?["duration_ms"] as? Int == 1250)
            #expect(Self.isClean(String(decoding: await Self.page(key).body, as: UTF8.self)))
        }
    }

    /// `GET /chats/{id}` shows them, so the rest of their calls can be read.
    @Test func aWorkspaceChatsCallsCanBePagedToo() async throws {
        try await ChatHistoryTestStorage.run {
            var (chat, key) = try Self.chat()
            chat.workspace = WorkspaceSessionContext(workspaceId: "ws", agentAddress: "0xhost", callerWallet: "0xa")
            ChatSessionsManager.shared.save(chat)
            #expect(await ChatMessagesAPI.chat(chat.id) == nil)
            #expect(await Self.page(key).status == 200)
        }
    }

    // MARK: - A whole reply

    /// Prints the frames in the file beside it; the reply goes on until the
    /// test adds a `result`.
    private static let fakeCLI = #"""
        #!/bin/sh
        case "$1" in --version) echo "2.1.356 (Claude Code)"; exit 0 ;; --help) exit 0 ;; esac
        echo '{"type":"system","subtype":"init","session_id":"s","tools":[]}'
        while IFS= read -r line; do
          case "$line" in
            *'"type":"user"'*)
              cat "$FRAMES"
              while [ ! -f "$FRAMES.end" ]; do sleep 0.05; done
              cat "$FRAMES.end" ;;
          esac
        done
        """#

    @Test func aClaudeCodeReplyIsKeptAndTheMacShowsWhatItAlwaysDid() async throws {
        try await PhoneChat.run {
            let directory = try HarnessFixtures.temporaryDirectory("tool-details")
            defer { try? FileManager.default.removeItem(at: directory) }
            let frames = directory.appendingPathComponent("frames")
            let script = try HarnessFixtures.writeExecutable(Self.fakeCLI, named: "claude", in: directory)
            let runtime = HarnessRuntime(
                name: "Fake Claude",
                kind: .claudeCode,
                executable: script.path,
                environment: ["FRAMES": frames.path, "MY_API_TOKEN": Self.value]
            )
            HarnessRuntimeStore.shared.upsert(runtime)
            var agent = Agent(name: "Coder", autonomousExec: AutonomousExecConfig(enabled: false))
            agent.runtime = .harness(runtime.id)
            AgentManager.shared.add(agent)
            let chat = PhoneChat(agent: agent.id, answers: true)
            let half = FakeKeys.github.count / 2
            let command = "curl -u \(FakeKeys.github) -H \(Self.value)"
            let lines = [
                ToolFrames.start("t1", "Bash"),
                // The key in two pieces, as it streams.
                ToolFrames.delta(#"{"command":"curl -u \#(FakeKeys.github.prefix(half))"#),
                ToolFrames.delta("\(FakeKeys.github.dropFirst(half))"),
                ToolFrames.use("t1", "Bash", ["command": command]),
                ToolFrames.result("t1", "Exit code 3\n\(FakeKeys.aws)", structured: "Error", isError: true),
                ToolFrames.start("t2", "Edit"),
                ToolFrames.use(
                    "t2",
                    "Edit",
                    ["file_path": "/x/a", "old_string": "b", "new_string": FakeKeys.github]
                ),
                ToolFrames.result("t2", "updated", structured: ToolFrames.edit("/x/a", "b", FakeKeys.github)),
                ToolFrames.result("s1", "from a subagent", parent: "t0"),
                ToolFrames.start("t3", "Bash"),
                ToolFrames.use("t3", "Bash", ["command": "sleep 60"]),
            ]
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: frames)

            let receiver = EventRecorder()
            let token = try #require(ChatEventHub.shared.reserve(chat.id))
            let stored = try #require(await ChatMessagesAPI.chat(chat.id))
            await ChatEventWatcher.shared.follow(stored, token: token, receiver: receiver, lastEventId: nil)
            try await chat.post(UUID(), "go")
            func tools(_ id: String) -> [[String: Any]] {
                receiver.events.filter { $0.name == "tool" }.map(\.data).filter { $0["id"] as? String == id }
            }
            let result: Result<Void, any Error>
            do {
                try await waitUntil(timeout: .seconds(60)) { tools("t3").last?["arguments"] is String }
                #expect(tools("t3").last?["status"] as? String == "running")
                let bash = try #require(tools("t1").last)
                #expect(bash["status"] as? String == "error" && bash["duration_ms"] is Int)
                #expect(bash["output"] as? String == "Exit code 3\n[REDACTED:aws]")
                let edit = try #require((tools("t2").last?["changes"] as? [[String: Any]])?.first)
                #expect(edit["added"] as? Int == 1 && (edit["diff"] as? String)?.contains("[REDACTED:github]") == true)
                #expect(tools("s1").isEmpty)

                // The Mac's rows: names and that they ended, no more.
                let turn = try #require(chat.session.turns.last { $0.role == .assistant })
                #expect(turn.remoteToolActivity.map(\.function.name) == ["Bash", "Edit", "tool", "Bash"])
                #expect(turn.remoteToolActivity.allSatisfy { $0.function.arguments.isEmpty })
                #expect(turn.remoteToolResults["t2"] == "Completed on the remote agent.")
                #expect(
                    turn.remoteToolResults["t1"]?.contains("The remote agent reported this tool call failed.") == true
                )

                try Data((ToolFrames.end + "\n").utf8).write(to: directory.appendingPathComponent("frames.end"))
                try await chat.idle()
                try await chat.settled()
                let (saved, text) = try await Self.get(chat.id)
                let calls = Self.calls(saved)
                #expect(calls.map { $0["id"] as? String } == ["t1", "t2", "t3"])
                #expect(calls.map { $0["status"] as? String } == ["error", "ok", "pending"])
                #expect(saved["tool_calls_total"] as? Int == 3)
                #expect(Self.isClean(text) && Self.isClean(receiver.raw.joined()))
                await ChatToolTraces.shared.drainForTesting()
                let files = try Self.filesOnDisk().map { String(decoding: try Data(contentsOf: $0), as: UTF8.self) }
                #expect(files.count == 1 && files.allSatisfy(Self.isClean), "\(Self.filesOnDisk())")
                #expect(ChatToolTraces.shared.current(.init(chat: chat.id, turn: turn.id)) == nil)
                result = .success(())
            } catch { result = .failure(error) }
            ChatEventHub.shared.leave(chat.id, token: token)
            ChatEventWatcher.shared.chatDeleted(chat.id)
            chat.session.stop()
            await HarnessSessionManager.shared.close(chatId: chat.id)
            _ = await AgentManager.shared.delete(id: agent.id)
            HarnessRuntimeStore.shared.remove(id: runtime.id)
            try result.get()
        }
    }

    // MARK: - Events

    /// While a secret can't be read, and again with the text once it can.
    @Test func eventsLeaveTheDetailsOutWhileASecretCannotBeRead() async throws {
        let hub = ChatEventHub()
        let (chat, receiver) = (UUID(), EventRecorder())
        let token = try #require(hub.reserve(chat))
        let tool = ChatEventFrame.Tool(
            turnId: UUID(),
            id: "a",
            name: "Edit",
            status: .ok,
            arguments: "x \(Self.value)",
            output: "y \(Self.value)",
            durationMs: 5,
            changes: [.init(path: "a", isNew: false, diff: Self.value)]
        )
        let frame = ChatEventFrame(reply: .init(id: UUID(), turnId: UUID()), tools: [tool])
        hub.join(
            chat,
            token: token,
            receiver: receiver,
            lastEventId: nil,
            frame: frame,
            messages: "[]",
            secrets: [:],
            hidesDetails: true
        )
        await hub.drain()
        let hidden = try #require((receiver.events.first?.data["tools"] as? [[String: Any]])?.first)
        #expect(hidden["arguments"] is NSNull && hidden["output"] is NSNull && hidden["changes"] == nil)
        #expect(hidden["truncated"] as? Bool == true && hidden["duration_ms"] as? Int == 5)
        hub.setSecrets(["DB": Self.value], for: chat)
        hub.update(chat, to: frame)
        await hub.drain()
        let shown = try #require(receiver.events.last { $0.name == "tool" }?.data)
        #expect(shown["output"] as? String == "y [REDACTED:DB]" && Self.isClean(receiver.raw.joined()))
    }

    @Test func eventsAndStateStaySmall() async throws {
        let hub = ChatEventHub()
        let (chat, receiver, turn) = (UUID(), EventRecorder(), UUID())
        let token = try #require(hub.reserve(chat))
        let long = String(repeating: "y", count: 60 * 1024)
        let tools = (0 ..< 300).map { index in
            ChatEventFrame.Tool(
                turnId: turn,
                id: "c\(index)",
                name: "Edit",
                status: .ok,
                arguments: long,
                output: long,
                durationMs: 5,
                changes: [.init(path: "a", isNew: false, added: 1, removed: 0, diff: long)]
            )
        }
        let frame = ChatEventFrame(reply: .init(id: UUID(), turnId: UUID()), tools: tools)
        hub.join(
            chat,
            token: token,
            receiver: receiver,
            lastEventId: nil,
            frame: frame,
            messages: "[]",
            secrets: [:]
        )
        await hub.drain()
        let state = try #require(receiver.events.first)
        let sent = try #require(state.data["tools"] as? [[String: Any]])
        #expect(sent.count == 300 && receiver.raw[0].utf8.count < 2 * 1024 * 1024)
        #expect(sent[0]["arguments"] is NSNull && sent[0]["changes"] == nil && sent[0]["truncated"] as? Bool == true)
        #expect(sent[0]["status"] as? String == "ok" && sent[0]["duration_ms"] as? Int == 5)
        let last = try #require(sent.last)
        for text in [last["arguments"], last["output"], (last["changes"] as? [[String: Any]])?.first?["diff"]] {
            #expect((text as? String)?.utf8.count == ChatEventHub.maxToolBytes)
        }
    }
}

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
