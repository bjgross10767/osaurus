//
//  AgentModelAPITests.swift
//  OsaurusCoreTests
//
//  `GET` / `PUT /agents/{id}/model` (`AgentModelAPI`): the body, each
//  refusal (which changes nothing), what a pick saves, in every direction between
//  runtimes and Osaurus's own loop, and the record of it. Who may call: `ModelsAPITests`, `SecureChannelE2ETests`.
//

import Foundation
import Testing

@testable import OsaurusCore

struct AgentModelAPIBodyTests {
    private func pick(_ body: String) -> AgentModelAPI.Pick? {
        try? AgentModelAPI.pick(from: Data(body.utf8)).get()
    }

    @Test func readsTheThreeKeys() {
        let (runtime, chat) = (UUID(), UUID())
        #expect(
            pick(#"{"runtime_id":"\#(runtime)","model":"opus","chat_id":"\#(chat)"}"#)
                == .init(runtimeId: runtime, model: "opus", chatId: chat)
        )
        #expect(pick(#"{"runtime_id":null,"model":"a\"b\\"}"#) == .init(model: #"a"b\"#))
        #expect(pick(#"{"runtime_id":"\#(runtime)","model":null}"#) == .init(runtimeId: runtime))
    }

    @Test(arguments: [
        "", "[]", "null", "{}",
        #"{"model":"opus"}"#,
        #"{"runtime_id":null}"#,
        #"{"runtime_id":"nope","model":"opus"}"#,
        #"{"runtime_id":1,"model":"opus"}"#,
        #"{"runtime_id":null,"model":true}"#,
        #"{"runtime_id":null,"model":{"a":"b"}}"#,
        #"{"runtime_id":null,"model":"x","chat_id":"nope"}"#,
        #"{"runtime_id":null,"model":"x","chat_id":null}"#,
        #"{"runtime_id":null,"model":"x","approved":"yes"}"#,
        #"{"runtime_id":null,"model":"x","runtimeChangeApproved":true}"#,
        #"{"runtime_id":null,"model":"x","model":"y"}"#,
        #"{"runtime_id":null,"runtime_id":null,"model":"x"}"#,
        #"{"runtime_id":null,"model":"x","mod\u0065l":"x"}"#,
    ])
    func refusesAnythingElse(_ body: String) {
        guard case .failure(let reply) = AgentModelAPI.pick(from: Data(body.utf8)) else {
            Issue.record("\(body) was read")
            return
        }
        #expect(reply.status == .badRequest)
        #expect("\(reply)".contains("invalid_request"))
    }

    /// `屁` is 0x5C41: its byte 0x5C looks like an escape, which would hide a
    /// repeated key from the count.
    @Test func refusesABodyThatIsNotUTF8() throws {
        let text = #"{"runtime_id":null,"runtime_id":"\#(UUID())","model":"屁"}"#
        let plain = #"{"runtime_id":null,"model":"x"}"#
        #expect(pick(plain) != nil)
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian, .utf16, .utf32LittleEndian] {
            for body in [text, plain] {
                let data = try #require(body.data(using: encoding))
                #expect((try? AgentModelAPI.pick(from: data).get()) == nil, "\(encoding)")
            }
        }
    }

    @Test func refusesALargeBody() {
        func reply(padding: Int) -> ModelsAPIReply? {
            let body = #"{"runtime_id":null,"model":"x"}"# + String(repeating: " ", count: padding)
            guard case .failure(let reply) = AgentModelAPI.pick(from: Data(body.utf8)) else { return nil }
            return reply
        }
        #expect(reply(padding: 16 * 1024 - 31) == nil)
        #expect(reply(padding: 16 * 1024 - 30)?.status == .payloadTooLarge)
    }
}

@Suite(.serialized)
@MainActor
struct AgentModelAPITests {

    // MARK: - Fixtures

    /// An agent on Osaurus's own loop with model `a`, two Claude Code runtimes
    /// and a Pi one. No CLI runs: `states` stands in for the checks.
    @MainActor
    private final class Fixture {
        var items = [
            ModelPickerItem(id: "agent-model/a", displayName: "Model A", source: .local),
            ModelPickerItem(id: "agent-model/b", displayName: "Model B", source: .local),
            ModelPickerItem(id: "agent-model/broken", displayName: "Broken", source: .local, isMLXFormat: false),
        ]
        let availability = HarnessRuntimeAvailability(observeRuntimeChanges: false)
        let claude = HarnessRuntime(name: "Claude Test", kind: .claudeCode)
        let other = HarnessRuntime(name: "Claude Other", kind: .claudeCode)
        let pi = HarnessRuntime(name: "Pi Test", kind: .piRPC)
        let agentId: UUID

        init() {
            var agent = AgentManager.newCustomAgentRecord(name: "Agent model \(UUID().uuidString)")
            agent.lastUsedModel = "agent-model/a"
            agent.claudeCode = ClaudeCodeAgentConfig(model: "opus", effort: "high")
            agentId = agent.id
            // The shared one checks each runtime that is added.
            HarnessRuntimeAvailability.shared.check = { _ in .ready }
            AgentModelChanges.from(nil) {
                for runtime in [claude, other, pi] { HarnessRuntimeStore.shared.upsert(runtime) }
            }
            AgentManager.shared.add(agent)
        }

        func states(_ states: [UUID: HarnessRuntimeAvailability.State]) async {
            availability.check = { states[$0.id] ?? .ready }
            availability.refresh(HarnessRuntimeStore.shared.all(), force: true)
            await availability.settle()
        }

        /// Puts the picker's rows back when a rebuild replaced them.
        func holdItems() async {
            _ = await ModelPickerItemCache.shared.currentItems()
            if ModelPickerItemCache.shared.items != items {
                ModelPickerItemCache.shared._setItemsForTesting(items)
            }
        }

        var agent: Agent { AgentManager.shared.agent(for: agentId)! }

        /// Setup leaves no record; a save as the agent editor's does.
        func change(recorded: Bool = false, _ body: (inout Agent) -> Void) {
            var agent = agent
            body(&agent)
            AgentModelChanges.from(recorded ? .mac : nil) { AgentManager.shared.update(agent) }
        }

        func get() async throws -> [String: Any] {
            await holdItems()
            return try Self.object(
                await AgentModelAPI.respond(agentId: agentId, body: nil, availability: availability),
                200
            )
        }

        func put(_ runtime: UUID?, _ model: String?, chat: UUID? = nil, of agent: UUID? = nil) async -> ModelsAPIReply {
            var body: [String: Any] = [
                "runtime_id": runtime?.uuidString as Any? ?? NSNull(), "model": model as Any? ?? NSNull(),
            ]
            body["chat_id"] = chat?.uuidString
            await holdItems()
            return await AgentModelAPI.respond(
                agentId: agent ?? agentId,
                body: try? JSONSerialization.data(withJSONObject: body),
                availability: availability
            )
        }

        func chat(model: String?, agentId: UUID? = nil, hostDevice: String? = nil) throws -> ChatSessionData {
            var chat = ChatSessionData(
                title: "Stored",
                createdAt: Date(timeIntervalSinceNow: -7200),
                updatedAt: Date(timeIntervalSinceNow: -3600),
                selectedModel: model,
                turns: [ChatTurnData(role: .user, content: "hi"), ChatTurnData(role: .assistant, content: "hello")],
                agentId: agentId ?? self.agentId
            )
            chat.hostDevice = hostDevice
            try ConversationStores.current.open()
            try ConversationStores.current.saveSession(chat)
            ChatSessionsManager.shared.refresh()
            return chat
        }

        static func object(_ reply: ModelsAPIReply, _ status: Int) throws -> [String: Any] {
            guard case .json(let got, let json) = reply else { throw CocoaError(.fileReadCorruptFile) }
            #expect(Int(got.code) == status, "\(json)")
            return try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        }
    }

    private func withFixture(_ body: @MainActor @Sendable @escaping (Fixture) async throws -> Void) async throws {
        try await PhoneChat.run {
            let fixture = Fixture()
            // Lets a rebuild under way end: it would replace them.
            _ = await ModelPickerItemCache.shared.currentItems()
            let previous = ModelPickerItemCache.shared._setItemsForTesting(fixture.items)
            await fixture.states([:])
            let result: Result<Void, any Error>
            do { result = .success(try await body(fixture)) } catch { result = .failure(error) }
            ModelPickerItemCache.shared._setItemsForTesting(previous)
            _ = await AgentManager.shared.delete(id: fixture.agentId)
            for runtime in [fixture.claude, fixture.other, fixture.pi] {
                HarnessRuntimeStore.shared.remove(id: runtime.id)
            }
            try result.get()
        }
    }

    private func expect(
        _ reply: ModelsAPIReply,
        _ status: Int,
        _ code: String,
        _ location: SourceLocation = #_sourceLocation
    ) {
        guard case .json(let got, let json) = reply else { return }
        #expect(Int(got.code) == status && json.contains(#""\#(code)""#), "\(json)", sourceLocation: location)
    }

    private func expect(
        _ result: Result<AgentModelAPI.Selection?, ModelsAPIReply>,
        _ status: Int,
        _ code: String,
        _ location: SourceLocation = #_sourceLocation
    ) {
        guard case .failure(let reply) = result else {
            Issue.record("Not refused", sourceLocation: location)
            return
        }
        expect(reply, status, code, location)
    }

    private func rows(_ object: [String: Any]) -> [String: [String: Any]] {
        let rows = object["runtimes"] as? [[String: Any]] ?? []
        return Dictionary(rows.map { ($0["name"] as? String ?? "", $0) }) { first, _ in first }
    }

    // MARK: - GET

    @Test func reads_anAgentOnItsOwnLoop() async throws {
        try await withFixture { f in
            await f.states([f.other.id: .needsSignIn])
            let object = try await f.get()
            #expect(object["agent_id"] as? String == f.agentId.uuidString)
            #expect(object["runtime_id"] is NSNull)
            #expect(object["model"] as? String == "agent-model/a")
            #expect(object["label"] as? String == "Model A")
            #expect(object["provider"] as? String == f.items[0].source.displayName)
            #expect(object["locked"] as? Bool == false)
            #expect(object["previous"] == nil, "only a PUT has it")
            let rows = rows(object)
            let claude = try #require(rows["Claude Test"])
            #expect(claude["kind"] as? String == "claude_code" && claude["state"] as? String == "ready")
            #expect(claude["needs_approval"] as? Bool == false)
            let choices = claude["choices"] as? [[String: Any]] ?? []
            #expect(choices.map { $0["id"] as? String } == ClaudeCodeModel.allCases.map(\.rawValue))
            #expect(rows["Claude Other"]?["state"] as? String == "needs_sign_in")
            let pi = try #require(rows["Pi Test"])
            #expect(pi["kind"] as? String == "pi" && pi["state"] as? String == "unknown")
            #expect((pi["choices"] as? [[String: Any]])?.first?["id"] is NSNull)
        }
    }

    @Test func reads_anAgentOnARuntime_andADeletedOne() async throws {
        try await withFixture { f in
            await f.states([f.claude.id: .notInstalled, f.other.id: .notInstalled])
            f.change { $0.runtime = .harness(f.claude.id) }
            let object = try await f.get()
            #expect(object["runtime_id"] as? String == f.claude.id.uuidString)
            #expect(object["model"] as? String == "opus" && object["label"] as? String == "Opus")
            #expect(object["provider"] as? String == "Claude Test")
            let rows = rows(object)
            // As in the Mac's picker: the agent's own stays, one that isn't installed doesn't.
            #expect(rows["Claude Test"]?["state"] as? String == "not_installed")
            #expect(rows["Claude Test"]?["needs_approval"] as? Bool == false)
            #expect(rows["Claude Other"] == nil)
            #expect(rows["Pi Test"]?["needs_approval"] as? Bool == false)

            let gone = UUID()
            f.change { $0.runtime = .harness(gone) }
            let missing = try await f.get()
            #expect(missing["runtime_id"] as? String == gone.uuidString)
            #expect(missing["label"] is NSNull && missing["provider"] is NSNull)
            #expect(self.rows(missing).values.allSatisfy { $0["needs_approval"] as? Bool == false })
        }
    }

    @Test func aRuntimeStillBeingChecked_isUnknown() async throws {
        try await withFixture { f in
            let slow = HarnessRuntimeAvailability(observeRuntimeChanges: false)
            slow.check = { _ in
                try? await Task.sleep(for: .milliseconds(700))
                return .needsSignIn
            }
            await slow.check([f.claude], timeout: .milliseconds(50))
            #expect(slow.state(of: f.claude.id) == nil, "it doesn't wait longer")
            let answer = AgentModelAPI.answer(for: f.agentId, items: f.items, availability: slow)
            #expect(answer.runtimes.first { $0.name == "Claude Test" }?.state == "unknown")
            await slow.check([f.claude], timeout: .seconds(10))
            #expect(slow.state(of: f.claude.id) == .needsSignIn, "the first check went on")
        }
    }

    // MARK: - PUT without a runtime change

    @Test func pickingAnotherModel_onItsOwnLoop() async throws {
        try await withFixture { f in
            let object = try Fixture.object(await f.put(nil, "agent-model/b"), 200)
            #expect(object["model"] as? String == "agent-model/b" && object["label"] as? String == "Model B")
            let previous = try #require(object["previous"] as? [String: Any])
            #expect(previous["model"] as? String == "agent-model/a" && previous["label"] as? String == "Model A")
            #expect(previous["runtime_id"] is NSNull)
            #expect(f.agent.lastUsedModel == "agent-model/b" && f.agent.defaultModel == nil)
            #expect(object["locked"] as? Bool == false, "a pick never locks")

            let again = try Fixture.object(await f.put(nil, "agent-model/b"), 200)
            #expect(again["previous"] is NSNull)
        }
    }

    @Test func pickingAnotherModel_insideTheRuntime() async throws {
        try await withFixture { f in
            f.change { $0.runtime = .harness(f.claude.id) }
            let object = try Fixture.object(await f.put(f.claude.id, "haiku"), 200)
            #expect(object["model"] as? String == "haiku" && object["provider"] as? String == "Claude Test")
            #expect((object["previous"] as? [String: Any])?["model"] as? String == "opus")
            #expect(f.agent.claudeCode == ClaudeCodeAgentConfig(model: "haiku", effort: "high"), "nothing else changes")
            #expect(f.agent.lastUsedModel == "agent-model/a")

            // Set already: fine, whatever the runtime's state.
            await f.states([f.claude.id: .needsSignIn])
            let same = try Fixture.object(await f.put(f.claude.id, "haiku"), 200)
            #expect(same["previous"] is NSNull)
        }
    }

    // MARK: - Refusals

    @Test func refusalsOfARuntimeChange_changeNothing() async throws {
        try await withFixture { f in
            await f.states([f.claude.id: .needsSignIn, f.other.id: .notInstalled])
            let before = f.agent
            self.expect(await f.put(f.claude.id, "opus"), 409, "runtime_needs_sign_in")
            self.expect(await f.put(f.other.id, "opus"), 409, "runtime_not_installed")
            #expect(f.agent == before)
            let records = try self.records()
            #expect(records.isEmpty)
        }
    }

    @Test func refusals_changeNothing() async throws {
        try await withFixture { f in
            f.change { $0.runtime = .harness(f.claude.id) }
            let before = f.agent
            self.expect(await f.put(UUID(), "opus"), 404, "runtime_not_found")
            self.expect(await f.put(f.claude.id, "gpt-6"), 400, "invalid_model")
            self.expect(await f.put(f.claude.id, nil), 400, "invalid_model")
            self.expect(await f.put(f.pi.id, "opus"), 400, "invalid_model")
            for model in [nil, "agent-model/none", "agent-model/broken", "opus"] {
                self.expect(await f.put(nil, model), 400, "invalid_model")
            }
            self.expect(await f.put(f.claude.id, "opus", of: UUID()), 404, "agent_not_found")
            await f.states([f.claude.id: .needsSignIn])
            self.expect(await f.put(f.claude.id, "haiku"), 409, "runtime_needs_sign_in")
            await f.states([f.claude.id: .notInstalled])
            self.expect(await f.put(f.claude.id, "haiku"), 409, "runtime_not_installed")
            #expect(f.agent == before)
        }
    }

    @Test func builtInAgents_areRefused() async throws {
        try await withFixture { f in
            for id in [Agent.defaultId, Agent.architectId, Agent.configuratorId, Agent.onboardingId] {
                let read = await AgentModelAPI.respond(agentId: id, body: nil, availability: f.availability)
                self.expect(read, 403, "built_in_agent_not_exposable")
                self.expect(await f.put(nil, "agent-model/b", of: id), 403, "built_in_agent_not_exposable")
            }
        }
    }

    @Test func aLockedAgent_keepsItsModel() async throws {
        try await withFixture { f in
            AgentModelChanges.from(nil) {
                AgentManager.shared.updateDefaultModel(for: f.agentId, model: "agent-model/a")
            }
            let object = try await f.get()
            #expect(object["locked"] as? Bool == true)
            #expect((object["runtimes"] as? [Any])?.isEmpty == true)
            self.expect(await f.put(nil, "agent-model/b"), 409, "model_locked")
            self.expect(await f.put(f.claude.id, "opus"), 409, "model_locked")
            let same = try Fixture.object(await f.put(nil, "agent-model/a"), 200)
            #expect(same["previous"] is NSNull)

            // On a runtime the lock rests, until the agent is back.
            f.change { $0.runtime = .harness(f.claude.id) }
            #expect(try await f.get()["locked"] as? Bool == false)
            self.expect(await f.put(nil, "agent-model/b"), 409, "model_locked")
            #expect(f.agent.runtime == .harness(f.claude.id) && f.agent.defaultModel == "agent-model/a")
            _ = try Fixture.object(await f.put(nil, "agent-model/a"), 200)
            #expect(f.agent.runtime == nil)
        }
    }

    /// A saved agent as the builds before the model lock wrote it: the last
    /// pick in `defaultModel`, Lock Model off. Neither chats nor the phone may
    /// find it locked.
    @Test func anUpgradedAgent_stillSwitchesPerChat() async throws {
        try await withFixture { f in
            let file = OsaurusPaths.agents().appendingPathComponent("\(f.agentId.uuidString).json")
            #expect(AgentStore.isSaved(f.agentId), "its last write is done")
            for lock in [nil, false] as [Bool?] {
                var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
                json["defaultModel"] = "agent-model/a"
                json["modelLocked"] = lock
                json["lastUsedModel"] = nil
                try JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic)
                let old = try AgentStore.loadPersisted(id: f.agentId)
                AgentModelChanges.from(nil) { AgentManager.shared.update(old) }
                #expect(AgentManager.shared.lockedModel(for: f.agentId) == nil)
                #expect(try await f.get()["model"] as? String == "agent-model/a", "it keeps its model")

                let phone = PhoneChat(agent: f.agentId)
                phone.session.applyPickerItems(f.items)
                #expect(phone.session.pinModelForRun("agent-model/a"))
                phone.session.save()
                let sibling = try f.chat(model: "agent-model/a")
                // In the chat's own picker, then from the phone in another chat.
                phone.session.selectedModel = "agent-model/b"
                phone.session.save()
                #expect(f.agent.lastUsedModel == "agent-model/b" && f.agent.defaultModel == nil)
                _ = try Fixture.object(await f.put(nil, "agent-model/a", chat: sibling.id), 200)
                #expect(f.agent.lastUsedModel == "agent-model/a" && f.agent.defaultModel == nil)
                let other = await ChatSessionStore.loadAsync(id: phone.id)
                #expect(other?.selectedModel == "agent-model/b", "it keeps its own")
                let stored = try AgentStore.loadPersisted(id: f.agentId)
                #expect(AgentManager.lockedModel(of: stored) == nil, "nor after a restart")
            }
        }
    }

    @Test func aModelSetInTheSettings_locksEveryChat() async throws {
        try await withFixture { f in
            let phone = PhoneChat(agent: f.agentId)
            phone.session.applyPickerItems(f.items)
            _ = try Fixture.object(await f.put(nil, "agent-model/b"), 200)
            AgentManager.shared.updateDefaultModel(for: f.agentId, model: "agent-model/a")
            #expect(phone.session.pinModelForRun("agent-model/b") == false)
            #expect(phone.session.selectedModel == "agent-model/a")
            #expect(try await f.get()["locked"] as? Bool == true)
            self.expect(await f.put(nil, "agent-model/b"), 409, "model_locked")
            let stored = try AgentStore.loadPersisted(id: f.agentId)
            #expect(AgentManager.lockedModel(of: stored) == "agent-model/a", "also after a restart")

            // Back to "Chosen in each chat": the phone can pick again.
            AgentManager.shared.updateDefaultModel(for: f.agentId, model: nil)
            _ = try Fixture.object(await f.put(nil, "agent-model/b"), 200)
            #expect(AgentManager.shared.lockedModel(for: f.agentId) == nil)
        }
    }

    // MARK: - Chats

    @Test func aClosedChat_followsAModelPick_andKeepsItsTurnsAndPlace() async throws {
        try await withFixture { f in
            let chat = try f.chat(model: "agent-model/a")
            let sibling = try f.chat(model: "agent-model/a")
            _ = try Fixture.object(await f.put(nil, "agent-model/b", chat: chat.id), 200)
            #expect(ChatSessionsManager.shared.session(for: chat.id)?.selectedModel == "agent-model/b")
            let stored = try #require(await ChatSessionStore.loadAsync(id: chat.id))
            #expect(stored.selectedModel == "agent-model/b" && stored.turns.count == 2)
            #expect(abs(stored.updatedAt.timeIntervalSince(chat.updatedAt)) < 1)
            #expect(ChatSessionsManager.shared.session(for: sibling.id)?.selectedModel == "agent-model/a")

            // The agent's model, but not yet the sibling's.
            let object = try Fixture.object(await f.put(nil, "agent-model/b", chat: sibling.id), 200)
            #expect(object["previous"] is [String: Any])
            #expect(ChatSessionsManager.shared.session(for: sibling.id)?.selectedModel == "agent-model/b")
        }
    }

    @Test func anOpenChat_followsAModelPick_throughAPickerRebuild() async throws {
        try await withFixture { f in
            let phone = PhoneChat(agent: f.agentId)
            phone.session.applyPickerItems(f.items)
            #expect(phone.session.pinModelForRun("agent-model/a"))
            phone.session.save()
            _ = try Fixture.object(await f.put(nil, "agent-model/b", chat: phone.id), 200)
            #expect(phone.session.selectedModel == "agent-model/b")
            // Someone picks another model for the agent afterwards: the chat keeps its pick.
            AgentManager.shared.updateLastUsedModel(for: f.agentId, model: "agent-model/a")
            let more = f.items + [ModelPickerItem(id: "agent-model/c", displayName: "Model C", source: .local)]
            phone.session.applyPickerItems(more)
            #expect(phone.session.selectedModel == "agent-model/b")
            #expect(f.agent.lastUsedModel == "agent-model/a", "following a pick never writes the agent")
        }
    }

    @Test func chatsThatAreNotTheAgentsHere_areNotFound() async throws {
        try await withFixture { f in
            let before = f.agent
            let others = try f.chat(model: nil, agentId: UUID())
            let elsewhere = try f.chat(model: nil, hostDevice: "device-of-another-mac")
            for id in [UUID(), others.id, elsewhere.id] {
                self.expect(await f.put(nil, "agent-model/b", chat: id), 404, "chat_not_found")
            }
            #expect(f.agent == before)
        }
    }

    @Test func aReplyingChat_takesAnotherModel_butNoRuntimePick() async throws {
        try await withFixture { f in
            let phone = PhoneChat(agent: f.agentId)
            phone.session.applyPickerItems(f.items)
            #expect(phone.session.pinModelForRun("agent-model/a"))
            phone.session.save()
            try await phone.busy()
            self.expect(await f.put(f.claude.id, "opus", chat: phone.id), 409, "chat_busy")
            #expect(f.agent.runtime == nil)
            _ = try Fixture.object(await f.put(nil, "agent-model/b", chat: phone.id), 200)
            #expect(phone.session.selectedModel == "agent-model/b")
            // From another chat, or none, it goes through.
            _ = try Fixture.object(await f.put(f.claude.id, "opus"), 200)
            self.expect(await f.put(f.claude.id, "haiku", chat: phone.id), 409, "chat_busy")
            self.expect(await f.put(nil, "agent-model/b", chat: phone.id), 409, "chat_busy")
            #expect(phone.session.isStreaming, "the reply goes on")
            phone.replies.endAll()
            try await phone.idle()
            #expect(phone.session.turns.last?.content == "ok")
            _ = try Fixture.object(await f.put(f.claude.id, "haiku", chat: phone.id), 200)
        }
    }

    @Test func aChatThePhoneRuns_isBusy() async throws {
        try await withFixture { f in
            f.change { $0.runtime = .harness(f.claude.id) }
            let chat = try f.chat(model: nil)
            RemoteSessionContinuation.beginPhoneRun(chat.id)
            self.expect(await f.put(f.claude.id, "haiku", chat: chat.id), 409, "chat_busy")
            RemoteSessionContinuation.endPhoneRun(chat.id)
            _ = try Fixture.object(await f.put(f.claude.id, "haiku", chat: chat.id), 200)
        }
    }

    @Test func aChatWithARemoteAgent_isNotFound() async throws {
        try await withFixture { f in
            let phone = PhoneChat(agent: f.agentId)
            phone.session.applyPickerItems(f.items)
            #expect(phone.session.pinModelForRun("agent-model/a"))
            phone.session.save()
            phone.session.headlessRemoteAgentBinding = .init(providerId: UUID(), effectiveModel: nil)
            let before = f.agent
            self.expect(await f.put(nil, "agent-model/b", chat: phone.id), 404, "chat_not_found")
            #expect(f.agent == before && phone.session.selectedModel == "agent-model/a")
            phone.session.headlessRemoteAgentBinding = nil
            _ = try Fixture.object(await f.put(nil, "agent-model/b", chat: phone.id), 200)
        }
    }

    /// A message sent to a closed chat waits its turn with a copy of the chat.
    @Test(arguments: [false, true]) func aQueuedMessage_runsOnTheModelPickedMeanwhile(picked: Bool) async throws {
        try await withFixture { f in
            let chat = try f.chat(model: "agent-model/a")
            let context = ExecutionContext(reattaching: chat)
            let state = BackgroundTaskState(
                id: context.id,
                taskTitle: "Queued",
                agentId: f.agentId,
                chatSession: context.chatSession,
                executionContext: context,
                status: .queued,
                currentStep: "Queued"
            )
            BackgroundTaskManager.shared.registerTaskForTesting(state)
            defer { BackgroundTaskManager.shared.finalizeTask(state.id) }
            if picked { _ = try Fixture.object(await f.put(nil, "agent-model/b", chat: chat.id), 200) }
            await f.holdItems()
            await context.prepare()
            context.chatSession.applyPickerItems(f.items)
            let expected = picked ? "agent-model/b" : "agent-model/a"
            #expect(context.chatSession.selectedModel == expected)
            context.chatSession.isDirty = true
            context.chatSession.save()
            #expect(ChatSessionsManager.shared.session(for: chat.id)?.selectedModel == expected)
            let stored = await ChatSessionStore.loadAsync(id: chat.id)
            #expect(stored?.selectedModel == expected)
        }
    }

    // MARK: - The sign-in check

    /// The last answer is a day old, and the runtime is signed out since.
    @Test func anOldReady_isCheckedAgainBeforeAPick() async throws {
        try await withFixture { f in
            #expect(f.availability.state(of: f.claude.id) == .ready)
            f.availability.check = { _ in
                try? await Task.sleep(for: .milliseconds(300))
                return .needsSignIn
            }
            f.availability.now = { Date(timeIntervalSinceNow: 86_400) }
            self.expect(await f.put(f.claude.id, "opus"), 409, "runtime_needs_sign_in")
            #expect(f.agent.runtime == nil)
        }
    }

    /// Nothing is known yet; then the caller doesn't wait for the answer.
    @Test func aPickWaitsForTheFirstCheck_andHangingUpSavesNothing() async throws {
        try await withFixture { f in
            for hangsUp in [false, true] {
                let slow = HarnessRuntimeAvailability(observeRuntimeChanges: false)
                slow.check = { _ in
                    try? await Task.sleep(for: .milliseconds(1000))
                    return .needsSignIn
                }
                let body = Data(#"{"runtime_id":"\#(f.claude.id)","model":"opus"}"#.utf8)
                let id = f.agentId
                let request = Task { @MainActor in
                    await AgentModelAPI.respond(agentId: id, body: body, availability: slow)
                }
                if hangsUp {
                    try await Task.sleep(for: .milliseconds(200))
                    request.cancel()
                    _ = await request.value
                } else {
                    self.expect(await request.value, 409, "runtime_needs_sign_in")
                }
                #expect(f.agent.runtime == nil)
                #expect(try self.records().isEmpty)
            }
        }
    }

    @Test func aPickThatIsMade_waitsForNoOtherCheck() async throws {
        try await withFixture { f in
            let slow = HarnessRuntimeAvailability(observeRuntimeChanges: false)
            slow.check = { _ in
                try? await Task.sleep(for: .seconds(3))
                return .ready
            }
            await f.holdItems()
            let clock = ContinuousClock()
            let start = clock.now
            let reply = await AgentModelAPI.respond(
                agentId: f.agentId,
                body: Data(#"{"runtime_id":null,"model":"agent-model/b"}"#.utf8),
                availability: slow
            )
            #expect(clock.now - start < .seconds(2))
            let object = try Fixture.object(reply, 200)
            #expect(self.rows(object)["Claude Test"]?["state"] as? String == "unknown")
        }
    }

    // MARK: - Runtime changes

    @Test func anAgentMovesInEveryDirection() async throws {
        try await withFixture { f in
            let gone = UUID()
            let places: [(runtime: UUID?, model: String?)] = [
                (nil, "agent-model/b"), (f.claude.id, "haiku"), (f.other.id, "sonnet"), (f.pi.id, nil),
            ]
            for start in places.map(\.runtime) + [gone] {
                for place in places where place.runtime != start {
                    f.change {
                        $0.runtime = start.map(AgentRuntime.harness)
                        $0.claudeCode?.model = "opus"
                        $0.lastUsedModel = "agent-model/a"
                    }
                    let from = try await f.get()
                    let object = try Fixture.object(await f.put(place.runtime, place.model), 200)
                    #expect(object["runtime_id"] as? String == place.runtime?.uuidString)
                    #expect(object["model"] as? String == place.model)
                    let previous = try #require(object["previous"] as? [String: Any])
                    for key in ["runtime_id", "model", "label", "provider"] {
                        #expect(previous[key] as? String == from[key] as? String, "\(key)")
                    }
                    #expect(f.agent.runtime == place.runtime.map(AgentRuntime.harness))
                    let stored = AgentStore.load(id: f.agentId)
                    #expect(stored?.runtime == f.agent.runtime && stored?.lastUsedModel == f.agent.lastUsedModel)
                    let record = try #require(try self.records().last)
                    #expect((record["old"] as? [String: Any])?["runtime_id"] as? String == start?.uuidString)
                    for key in ["runtime_id", "model", "label", "provider"] {
                        let new = record["new"] as? [String: Any]
                        #expect(new?[key] as? String == object[key] as? String, "the line says what was saved: \(key)")
                    }
                    #expect(record["provider_changed"] as? Bool == true)
                }
            }
            #expect(try self.records().count == 16)
        }
    }

    @Test func aPickSavesWhatTheMacsPickerSaves() async throws {
        try await withFixture { f in
            let chat = try f.chat(model: "agent-model/a")
            let start = f.agent
            _ = try Fixture.object(await f.put(f.claude.id, "haiku", chat: chat.id), 200)
            #expect(ChatSessionsManager.shared.session(for: chat.id)?.selectedModel == "agent-model/a")
            let overHTTP = f.agent
            AgentManager.shared.update(start)
            let option = ChatHarnessPickerOption.options(for: f.claude).first { $0.claudeModel == "haiku" }
            AgentManager.shared.applyHarnessPick(option, for: f.agentId)
            #expect(try Self.withoutDate(f.agent) == Self.withoutDate(overHTTP))

            _ = try Fixture.object(await f.put(nil, "agent-model/b", chat: chat.id), 200)
            #expect(ChatSessionsManager.shared.session(for: chat.id)?.selectedModel == "agent-model/b")
        }
    }

    private static func fields(_ agent: Agent?) throws -> [String: NSObject] {
        let json = try JSONEncoder().encode(try #require(agent))
        return try #require(JSONSerialization.jsonObject(with: json) as? [String: NSObject])
    }

    private static func withoutDate(_ agent: Agent?) throws -> [String: NSObject] {
        try fields(agent).filter { $0.key != "updatedAt" }
    }

    /// An agent set up like the owner's own coders: a folder, shell and write
    /// rights, picked tools and skills.
    @Test func nothingElseOfTheAgentChanges_eitherWay() async throws {
        try await withFixture { f in
            f.change {
                $0.systemPrompt = "Keep the calendar."
                $0.claudeCode = ClaudeCodeAgentConfig(
                    mode: ClaudeCodeMode.allCases.last ?? .agent,
                    allowWrites: true,
                    allowShell: true,
                    osaurusTools: true,
                    allowOsaurusConfigWrites: true,
                    model: "opus",
                    effort: "high"
                )
                $0.temperature = 0.3
                $0.maxTokens = 4096
                $0.autonomousExec = AutonomousExecConfig(enabled: false)
                $0.toolSelectionMode = .manual
                $0.manualToolNames = ["file_read", "shell_run"]
                $0.skillNames = ["atlas"]
                $0.sharedToolApproval = .deny
                $0.settings.toolApprovalMode = .ask
                $0.settings.toolPolicies = ["shell_run": .ask]
                $0.workingFolderPath = "/tmp/agent-model"
                $0.workingFolderBookmark = Data([1, 2, 3])
            }
            @MainActor func change(_ runtime: UUID?, _ model: String) async throws -> Set<String> {
                let before = try Self.fields(AgentStore.load(id: f.agentId))
                #expect((before["claudeCode"] as? [String: Any])?["effort"] as? String == "high")
                _ = try Fixture.object(await f.put(runtime, model), 200)
                var (old, new) = (before, try Self.fields(AgentStore.load(id: f.agentId)))
                #expect(try Self.withoutDate(f.agent) == new.filter { $0.key != "updatedAt" })
                // Inside the Claude Code settings only the alias may differ.
                var (oldClaude, newClaude) = (
                    old.removeValue(forKey: "claudeCode") as? [String: NSObject] ?? [:],
                    new.removeValue(forKey: "claudeCode") as? [String: NSObject] ?? [:]
                )
                let alias = oldClaude.removeValue(forKey: "model") != newClaude.removeValue(forKey: "model")
                #expect(oldClaude == newClaude && !oldClaude.isEmpty)
                let keys = Set(old.keys).union(new.keys).filter { old[$0] != new[$0] }
                // Stored to the second, so it need not differ here.
                return keys.union(alias ? ["claudeCode.model"] : []).subtracting(["updatedAt"])
            }
            let onto = try await change(f.claude.id, "haiku")
            #expect(onto == ["runtime", "claudeCode.model"])
            let back = try await change(nil, "agent-model/b")
            #expect(back == ["runtime", "lastUsedModel"])
        }
    }

    // MARK: - What the gateway sends

    @Test func takesTheGatewaysBodies() async throws {
        try await withFixture { f in
            let chat = try f.chat(model: "agent-model/a")
            let long = "agent-model/" + String(repeating: "x", count: 188)
            f.items.append(ModelPickerItem(id: long, displayName: "Long", source: .local))
            await f.holdItems()
            for body in [
                #"{"runtime_id":null,"model":"\#(long)","chat_id":"\#(chat.id.uuidString.uppercased())"}"#,
                #"{"runtime_id":null,"model":"agent-model/b"}"#,
            ] {
                let reply = await AgentModelAPI.respond(
                    agentId: try #require(UUID(uuidString: f.agentId.uuidString.uppercased())),
                    body: Data(body.utf8),
                    availability: f.availability
                )
                _ = try Fixture.object(reply, 200)
            }
            #expect(long.count == 200)
            #expect(ChatSessionsManager.shared.session(for: chat.id)?.selectedModel == long)
            #expect(f.agent.lastUsedModel == "agent-model/b")
            self.expect(await f.put(nil, nil), 400, "invalid_model")
        }
    }

    // MARK: - The record and the flag

    private func records() throws -> [[String: Any]] {
        guard let text = try? String(contentsOf: AgentModelChangeLog.file(), encoding: .utf8) else { return [] }
        return try text.split(separator: "\n").map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    @Test func onlyChangesAreRecorded_oneLineEach() async throws {
        try await withFixture { f in
            let name = "Eve\n{\"v\":1}\u{2028}\u{85}x"
            f.change { $0.name = name }
            _ = await f.put(nil, "agent-model/a")
            _ = await f.put(UUID(), "opus")
            _ = await f.put(nil, "agent-model/none")
            #expect(try self.records().isEmpty)

            _ = try Fixture.object(await f.put(nil, "agent-model/b"), 200)
            _ = await f.put(nil, "agent-model/b")
            let first = try #require(try self.records().first)
            #expect(try self.records().count == 1)
            #expect(
                Set(first.keys) == [
                    "v", "id", "at", "source", "route", "agent_id", "agent_name", "old", "new", "provider_changed",
                ]
            )
            #expect(first["v"] as? Int == 1 && first["source"] as? String == "http")
            #expect(first["route"] as? String == "model" && first["agent_name"] as? String == name)
            #expect(first["agent_id"] as? String == f.agentId.uuidString)
            #expect((first["id"] as? String).flatMap(UUID.init(uuidString:)) != nil)
            #expect((first["at"] as? String)?.hasSuffix("Z") == true)
            let (old, new) = (first["old"] as? [String: Any], first["new"] as? [String: Any])
            #expect(old?["model"] as? String == "agent-model/a" && new?["model"] as? String == "agent-model/b")
            #expect(new?["label"] as? String == "Model B" && new?["runtime_id"] is NSNull)
            #expect(first["provider_changed"] as? Bool == false)
            let raw = try String(contentsOf: AgentModelChangeLog.file(), encoding: .utf8)
            #expect(!raw.contains("\u{2028}") && !raw.contains("\u{85}"))

            _ = try Fixture.object(await f.put(f.claude.id, "haiku"), 200)
            let body = Data(#"{"model":"opus"}"#.utf8)
            #expect(ModelsAPI.coderModel(agentId: f.agentId, body: body).status == .ok)
            #expect(ModelsAPI.coderModel(agentId: f.agentId, body: body).status == .ok)
            #expect(ModelsAPI.coderModel(agentId: f.agentId, body: Data(#"{"model":"x"}"#.utf8)).status == .badRequest)
            #expect(ModelsAPI.coderModel(agentId: f.agentId, body: nil).status == .ok)
            let all = try self.records()
            #expect(all.map { $0["route"] as? String } == ["model", "model", "coder-model"])
            #expect(all[1]["provider_changed"] as? Bool == true && all[2]["provider_changed"] as? Bool == false)
            #expect((all[2]["old"] as? [String: Any])?["model"] as? String == "haiku")
        }
    }

    @Test func everyChangeIsRecorded_withItsSource_andOnePickIsOneLine() async throws {
        try await withFixture { f in
            let manager = AgentManager.shared
            await f.holdItems()
            @MainActor func lines(_ body: @MainActor () async throws -> Void) async throws -> [String] {
                let before = try self.records().count
                try await body()
                return try self.records().dropFirst(before).map { row in
                    let (old, new) = (row["old"] as? [String: Any], row["new"] as? [String: Any])
                    return "\(row["source"] ?? "") \(old?["model"] ?? "") > \(new?["model"] ?? "")"
                }
            }
            // The picker: a runtime row, then a model row, which saves twice.
            let haiku = ChatHarnessPickerOption.options(for: f.claude).first { $0.claudeModel == "haiku" }
            #expect(
                try await lines { manager.applyHarnessPick(haiku, for: f.agentId) } == ["mac agent-model/a > haiku"]
            )
            let back = try await lines {
                AgentModelChanges.asOnePick {
                    manager.applyHarnessPick(nil, for: f.agentId)
                    manager.updateLastUsedModel(for: f.agentId, model: "agent-model/b")
                }
            }
            #expect(back == ["mac haiku > agent-model/b"])
            // The agent editor saves the whole agent.
            #expect(
                try await lines { f.change(recorded: true) { $0.lastUsedModel = "agent-model/a" } }
                    == ["mac agent-model/b > agent-model/a"]
            )
            // Nothing it runs on changed, it was only read, or it is a migration.
            let none = try await lines {
                f.change(recorded: true) { $0.name = "Renamed" }
                manager.updateLastUsedModel(for: f.agentId, model: "agent-model/a")
                f.change(recorded: true) { $0.claudeCode?.effort = "low" }
                f.change { $0.lastUsedModel = "agent-model/b" }
                f.change { $0.lastUsedModel = "agent-model/a" }
                var onDisk = f.agent
                onDisk.lastUsedModel = "agent-model/b"
                AgentStore.save(onDisk)
                manager.refresh()
                #expect(f.agent.lastUsedModel == "agent-model/b")
            }
            #expect(none.isEmpty, "\(none)")

            // A settings document, whoever applies it.
            var entry = AgentEntry(name: "Renamed")
            entry.runtime = "Claude Test"
            var document = OsaurusConfigDocument()
            document.agents = [entry]
            let applied = try await lines { _ = await ConfigApplier.apply(document: document, prune: false) }
            #expect(applied == ["config_apply agent-model/b > haiku"])
            #expect(try self.records().last?["provider_changed"] as? Bool == true)
            #expect(try self.records().last?["route"] is NSNull)
            // The iPhone sets its other model, while it is on a runtime.
            let dormant = try await lines {
                _ = await SyncManageFeed.perform(
                    .init(
                        id: "m1",
                        op: .setModel,
                        agentId: f.agentId.uuidString,
                        model: "agent-model/a",
                        requestedMs: 0
                    )
                )
            }
            #expect(dormant == ["sync agent-model/b > agent-model/a"])
            #expect(f.agent.defaultModel == nil, "nor does a pick from the iPhone lock")
            let line = try #require(try self.records().last)
            #expect((line["new"] as? [String: Any])?["runtime_id"] is NSNull)
            #expect(line["provider_changed"] as? Bool == false)
        }
    }

    /// Work a save starts, as an observer of it may, is not part of it.
    @Test(arguments: [false, true]) func aTaskStartedByASave_isRecordedAsItsOwn(byDocument: Bool) async throws {
        try await withFixture { f in
            let id = f.agentId
            var started: Task<Void, Never>?
            let observer = NotificationCenter.default.addObserver(forName: .agentUpdated, object: nil, queue: nil) {
                let changed = $0.object as? UUID
                MainActor.assumeIsolated {
                    guard changed == id, started == nil else { return }
                    started = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        AgentManager.shared.updateDefaultModel(for: id, model: "agent-model/c")
                    }
                }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            if byDocument {
                var entry = AgentEntry(name: f.agent.name)
                entry.runtime = "Claude Test"
                var document = OsaurusConfigDocument()
                document.agents = [entry]
                _ = await ConfigApplier.apply(document: document, prune: false)
            } else {
                _ = try Fixture.object(await f.put(f.claude.id, "haiku"), 200)
            }
            await (try #require(started)).value
            let sources = try self.records().map { $0["source"] as? String }
            #expect(sources == [byDocument ? "config_apply" : "http", "mac"])
        }
    }

    @Test func anAgentADocumentAdds_hasNoLine() async throws {
        try await withFixture { f in
            var entry = AgentEntry(name: "Added \(UUID().uuidString)")
            entry.runtime = "Claude Test"
            var document = OsaurusConfigDocument()
            document.agents = [entry]
            _ = await ConfigApplier.apply(document: document, prune: false)
            let added = try #require(AgentManager.shared.agents.first { $0.name == entry.name })
            #expect(added.runtime == .harness(f.claude.id))
            #expect(try self.records().isEmpty)
            _ = await AgentManager.shared.delete(id: added.id)
        }
    }

    @Test func anAgentThatCannotBeSaved_isNotChanged() async throws {
        try await withFixture { f in
            let chat = try f.chat(model: "agent-model/a")
            #expect(AgentStore.isSaved(f.agentId))
            let folder = OsaurusPaths.agents().path
            func allow(_ mode: Int) throws {
                try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder)
            }
            try allow(0o500)
            defer { try? allow(0o700) }
            for (runtime, model) in [(nil, "agent-model/b"), (f.claude.id, "haiku")] as [(UUID?, String)] {
                let lines = try self.records().count
                self.expect(await f.put(runtime, model, chat: chat.id), 500, "save_failed")
                #expect(f.agent.runtime == nil && f.agent.lastUsedModel == "agent-model/a")
                #expect(f.agent.claudeCode?.model == "opus")
                #expect(ChatSessionsManager.shared.session(for: chat.id)?.selectedModel == "agent-model/a")
                // The line was there first, so the way back has one too.
                let new = try self.records().dropFirst(lines)
                #expect(new.count == 2)
                #expect(new.first?["old"] as? NSDictionary == new.last?["new"] as? NSDictionary)
                #expect(new.first?["new"] as? NSDictionary == new.last?["old"] as? NSDictionary)
            }
            try allow(0o700)
            _ = try Fixture.object(await f.put(nil, "agent-model/b", chat: chat.id), 200)
        }
    }

    @Test func aLinkedRecordFolder_isRefused() async throws {
        try await withFixture { f in
            let folder = AgentModelChangeLog.file().deletingLastPathComponent()
            let elsewhere = OsaurusPaths.root().appendingPathComponent("elsewhere")
            try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
            self.expect(await f.put(nil, "agent-model/b"), 500, "record_failed")
            #expect(f.agent.lastUsedModel == "agent-model/a")
            #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        }
    }

    @Test func theBuiltInAgentsAndInheritedDefaultsAreRecorded() async throws {
        try await withFixture { f in
            let manager = AgentManager.shared
            let (start, architect) = (DefaultAgentConfigurationStore.load(), ArchitectConfigurationStore.load())
            let chat = ChatConfigurationStore.load()
            AgentModelChanges.from(nil) {
                var chat = chat
                chat.defaultModel = "agent-model/a"
                ChatConfigurationStore.save(chat)
                manager.updateRuntime(.builtIn, for: Agent.defaultId)
                manager.updateDefaultModel(for: Agent.defaultId, model: "agent-model/a")
            }
            await f.holdItems()
            #expect(try self.records().isEmpty)

            manager.updateDefaultModel(for: Agent.defaultId, model: "agent-model/b")
            var changed = ChatConfigurationStore.load()
            changed.defaultModel = "agent-model/b"
            ChatConfigurationStore.save(changed)
            changed.systemPrompt += " "
            ChatConfigurationStore.save(changed)
            let inherited = try self.records()
            #expect(inherited.count == 2)
            for row in inherited {
                #expect(row["agent_id"] is NSNull && row["source"] as? String == "mac")
                #expect(row["agent_name"] as? String == "default for all agents that inherit")
                #expect((row["old"] as? [String: Any])?["model"] as? String == "agent-model/a")
                #expect((row["new"] as? [String: Any])?["label"] as? String == "Model B")
            }

            // Their own: the runtime.
            for id in [Agent.defaultId, Agent.architectId] {
                manager.updateRuntime(.harness(f.pi.id), for: id)
                let last = try #require(try self.records().last)
                #expect(last["agent_id"] as? String == id.uuidString)
                #expect((last["new"] as? [String: Any])?["provider"] as? String == "Pi Test")
            }
            #expect(try self.records().count == 4)
            AgentModelChanges.from(nil) {
                DefaultAgentConfigurationStore.save(start)
                ArchitectConfigurationStore.save(architect)
                ChatConfigurationStore.save(chat)
            }
            #expect(try self.records().count == 4)
        }
    }

    @Test func aChangeOnTheMac_goesThroughWithoutItsLine() async throws {
        try await withFixture { f in
            try FileManager.default.createDirectory(
                at: AgentModelChangeLog.file(),
                withIntermediateDirectories: true
            )
            AgentManager.shared.updateDefaultModel(for: f.agentId, model: "agent-model/b")
            #expect(f.agent.defaultModel == "agent-model/b")
        }
    }

    @Test func withoutARecord_nothingChanges() async throws {
        try await withFixture { f in
            let chat = try f.chat(model: "agent-model/a")
            let file = AgentModelChangeLog.file()
            let target = OsaurusPaths.root().appendingPathComponent("elsewhere.txt")
            try Data("untouched".utf8).write(to: target)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            // A link in its place, then a folder.
            for blocked in [true, false] {
                if blocked {
                    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
                } else {
                    try FileManager.default.removeItem(at: file)
                    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
                }
                for runtime in [nil, f.claude.id] {
                    f.change { $0.runtime = runtime.map(AgentRuntime.harness) }
                    let before = f.agent
                    self.expect(await f.put(nil, "agent-model/b", chat: chat.id), 500, "record_failed")
                    self.expect(await f.put(f.other.id, "haiku", chat: chat.id), 500, "record_failed")
                    if runtime != nil {
                        let alias = ModelsAPI.coderModel(agentId: f.agentId, body: Data(#"{"model":"haiku"}"#.utf8))
                        self.expect(alias, 500, "record_failed")
                    }
                    #expect(f.agent == before)
                    #expect(AgentStore.load(id: f.agentId)?.runtime == before.runtime)
                    #expect(ChatSessionsManager.shared.session(for: chat.id)?.selectedModel == "agent-model/a")
                }
            }
            #expect(try String(contentsOf: target, encoding: .utf8) == "untouched")
            try FileManager.default.removeItem(at: file)
            _ = try Fixture.object(await f.put(nil, "agent-model/b", chat: chat.id), 200)
        }
    }

    @Test func aValueThatLooksLikeAFlagIsNoArgumentName() {
        let names = HarnessRuntimeChange.argumentNames
        #expect(names(["--token", "--SECRET", "--model=opus", "-v"]) == ["--token", "--model", "-v"])
        #expect(names(["-k", "-SECRET", "plain", "--add-dir"]) == ["-k", "--add-dir"])
        #expect(names(["--a=1", "--b=2"]) == ["--a", "--b"])
        #expect(names([]).isEmpty)
    }

    @Test func runtimeChangesAreRecorded_withoutAnyValue() async throws {
        try await withFixture { f in
            var runtime = HarnessRuntime(
                name: "Work",
                kind: .claudeCode,
                executable: "/opt/claude",
                arguments: ["--token=SECRET1", "--token", "SECRET2", "-kSECRET3", "--key SECRET4", "SECRET5"],
                environment: ["CLAUDE_CONFIG_DIR": "/SECRET6", "KEEP": "SECRET7"]
            )
            let store = HarnessRuntimeStore.shared
            store.upsert(runtime)
            store.upsert(runtime)
            runtime.environment["CLAUDE_CONFIG_DIR"] = "/SECRET8"
            store.upsert(runtime)
            runtime.arguments[5] = "SECRET9"
            runtime.executable = "/opt/other"
            store.upsert(runtime)
            store.remove(id: runtime.id)
            store.remove(id: runtime.id)

            let rows = try self.records()
            #expect(rows.map { $0["action"] as? String } == ["added", "changed", "changed", "removed"])
            for row in rows {
                #expect(row["kind"] as? String == "runtime" && row["source"] as? String == "mac")
                #expect(row["runtime_id"] as? String == runtime.id.uuidString && row["v"] as? Int == 1)
            }
            try #require(rows.count == 4)
            #expect(rows[0]["old"] is NSNull && rows[3]["new"] is NSNull)
            let new = try #require(rows[0]["new"] as? [String: Any])
            #expect(new["name"] as? String == "Work" && new["type"] as? String == "claude_code")
            #expect(new["executable"] as? String == "/opt/claude")
            #expect(new["argument_names"] as? [String] == ["--token", "--token", "-k"])
            #expect(new["argument_count"] as? Int == 6)
            #expect(new["environment_names"] as? [String] == ["CLAUDE_CONFIG_DIR", "KEEP"])
            #expect(rows[1]["changed"] as? [String] == ["environment"])
            #expect(rows[1]["environment_changed"] as? [String] == ["CLAUDE_CONFIG_DIR"])
            #expect(rows[2]["changed"] as? [String] == ["executable", "arguments"])
            #expect((rows[2]["environment_changed"] as? [String])?.isEmpty == true)
            let raw = try String(contentsOf: AgentModelChangeLog.file(), encoding: .utf8)
            #expect(!raw.contains("SECRET"))
            let change = try #require(HarnessRuntimeChange(from: nil, to: runtime, source: .mac))
            #expect(!change.logLine.contains("SECRET"))

            // A settings document; then one that can't be recorded.
            var document = OsaurusConfigDocument()
            var entry = HarnessRuntimeEntry(name: "Claude Test")
            entry.executable = "/opt/third"
            document.harnessRuntimes = [entry]
            _ = await ConfigApplier.apply(document: document, prune: false)
            #expect(try self.records().last?["source"] as? String == "config_apply")
            #expect(try self.records().last?["changed"] as? [String] == ["executable"])
            store.resetForTests()
            #expect(store.runtime(id: f.claude.id)?.executable == "/opt/third")
            #expect(try self.records().count == 5, "reading them from disk is no change")

            try FileManager.default.removeItem(at: AgentModelChangeLog.file())
            try FileManager.default.createDirectory(
                at: AgentModelChangeLog.file(),
                withIntermediateDirectories: false
            )
            store.remove(id: f.claude.id)
            #expect(store.runtime(id: f.claude.id) == nil)
        }
    }

    @Test func theFileIsPrivate_andHalfALineIsClosed() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("model-changes.jsonl")
        try AgentModelChangeLog.append(Data("one".utf8), to: file)
        func mode(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        #expect(try mode(folder) == 0o700 && mode(file) == 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("ha".utf8))
        try handle.close()
        try AgentModelChangeLog.append(Data("two".utf8), to: file)
        try AgentModelChangeLog.append(Data("three".utf8), to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "one\nha\ntwo\nthree\n")
        #expect(try mode(folder) == 0o700)
    }

    @Test func theSystemLogNamesIdsOnly() {
        let change = AgentModelChange(
            id: UUID(),
            at: Date(),
            source: .http(.model),
            agentId: UUID(),
            agentName: "Private name",
            old: .init(model: "a", label: "A", provider: "Secret name"),
            new: .init(runtimeId: UUID(), model: "opus", label: "Opus", provider: "Work account")
        )
        #expect(change.logLine.contains("old: runtime=built-in model=a"))
        for name in ["Private name", "Secret name", "Work account"] { #expect(!change.logLine.contains(name)) }
    }

    @Test func theFeatureIsListed_onlyOnceAnnounced() async throws {
        try await withFixture { f in
            let file = OsaurusPaths.config().appendingPathComponent("agent-model-api.json")
            #expect(!HTTPHandler.connectFeatures.contains("agent_model"))
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            for (text, listed) in [
                (#"{"announced": true}"#, true), (#"{"announced": false}"#, false), (#"{"announced": 1}"#, false),
                (#"{"announced": "true"}"#, false), ("{", false), ("", false), (#"{"announced":true}"#, true),
            ] {
                try Data(text.utf8).write(to: file)
                #expect(HTTPHandler.connectFeatures.contains("agent_model") == listed, "\(text)")
            }
            try FileManager.default.removeItem(at: file)
            #expect(!HTTPHandler.connectFeatures.contains("agent_model"))
            _ = try await f.get()
        }
    }
}
