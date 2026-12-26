// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
@Suite("Parity projects", .serialized)
struct ChatProjectsFeatureTests {
    private typealias Routes = ChatsAPIRouteTests

    /// Runs `body` with a chat, a server and a project of its own.
    private func withProject(
        _ body: @MainActor @Sendable @escaping (ChatsRouteTestServer, PhoneChat, Project) async throws -> Void
    ) async throws {
        try await PhoneChat.run {
            var project = ProjectManager.shared.create(name: "Parity \(UUID().uuidString)")
            project.instructions = "secret instructions"
            project.folderPath = "/Users/someone/Code/atlas"
            project.defaultAgentId = UUID()
            ProjectManager.shared.update(project)
            let chat = PhoneChat()
            let server = try await startChatsRouteTestServer(validator: .forAlice(), trustLoopback: true)
            let result: Result<Void, any Error>
            do { result = .success(try await body(server, chat, project)) } catch { result = .failure(error) }
            await server.shutdown()
            ChatSessionsManager.shared.deleteProject(id: project.id)
            try result.get()
        }
    }

    private func put(_ server: ChatsRouteTestServer, _ chat: UUID, _ body: String) async throws -> Routes.Response {
        let path = "/chats/\(chat.uuidString)/project"
        return try await Routes.send(server, "PUT", path, headers: try Routes.ownerKey(), body: body)
    }

    /// Asks, and agrees to what is asked back.
    private func agree(_ server: ChatsRouteTestServer, _ chat: UUID, _ project: Project) async throws
        -> Routes.Response
    {
        let asked = try await put(server, chat, #"{"project_id":"\#(project.id.uuidString)"}"#)
        return try await put(server, chat, try Self.agreement(to: asked, project))
    }

    private static func agreement(to asked: Routes.Response, _ project: Project) throws -> String {
        let error = try #require(try asked.object()["error"] as? [String: Any], "\(asked.text)")
        let body: [String: Any] = [
            "project_id": project.id.uuidString.lowercased(),
            "confirm": try #require(error["confirm"] as? [String], "\(asked.text)"),
            "digest": try #require(error["digest"] as? String),
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
    }

    private func row(_ server: ChatsRouteTestServer, _ project: Project) async throws -> [String: Any] {
        let answer = try await Routes.send(server, "GET", "/projects", headers: try Routes.ownerKey())
        #expect(answer.status == 200)
        #expect(!answer.text.contains("secret instructions") && !answer.text.contains("someone"))
        let rows = try #require(try answer.object()["projects"] as? [[String: Any]])
        return try #require(rows.first { $0["project_id"] as? String == project.id.uuidString })
    }

    @Test func listsProjectsWithoutPathsOrInstructions() async throws {
        try await withProject { server, chat, project in
            let before = try await row(server, project)
            #expect(
                Set(before.keys) == [
                    "project_id", "name", "default_agent_id", "folder", "chat_count", "updated_at",
                ]
            )
            #expect(before["name"] as? String == project.name && before["chat_count"] as? Int == 0)
            #expect(before["default_agent_id"] is NSNull, "its agent is gone")
            let folder = try #require(before["folder"] as? [String: Any])
            #expect(folder["name"] as? String == "atlas" && folder["hint"] as? String == "Code/atlas")
            let id = try #require(folder["folder_id"] as? String)
            #expect(id.wholeMatch(of: /d_[0-9a-f]{32}/) != nil, "\(id)")

            ChatSessionsManager.shared.setProject(id: chat.id, projectId: project.id)
            #expect(try await row(server, project)["chat_count"] as? Int == 1)
            ChatSessionsManager.shared.setArchived(id: chat.id, archived: true)
            #expect(try await row(server, project)["chat_count"] as? Int == 0, "as the Mac counts")
        }
    }

    @Test func movesAChatAndEveryOpenCopyOfIt() async throws {
        try await withProject { server, chat, project in
            let updated = ChatSessionsManager.shared.session(for: chat.id)?.updatedAt
            for again in [false, true] {
                let moved =
                    again
                    ? try await put(server, chat.id, #"{"project_id":"\#(project.id.uuidString.lowercased())"}"#)
                    : try await agree(server, chat.id, project)
                #expect(moved.status == 200, "\(moved.text)")
                #expect(try moved.object()["project_id"] as? String == project.id.uuidString)
            }
            #expect(chat.session.projectId == project.id, "its next save must not put the old one back")
            #expect(ChatSessionsManager.shared.session(for: chat.id)?.updatedAt == updated)
            let removed = try await put(server, chat.id, #"{"project_id":null}"#)
            #expect(try removed.status == 200 && removed.object()["project_id"] is NSNull)
            #expect(chat.session.projectId == nil)
        }
    }

    @Test func aChatTheListDoesNotKnowYetIsFoundOnDisk() async throws {
        try await withProject { server, _, project in
            var stored = ChatSessionData(title: "On disk", turns: [ChatTurnData(role: .user, content: "hi")])
            stored.projectId = project.id
            ChatSessionStore.save(stored)
            #expect(ChatSessionsManager.shared.session(for: stored.id) == nil)
            let there = try await put(server, stored.id, #"{"project_id":"\#(project.id.uuidString)"}"#)
            #expect(there.status == 200, "\(there.text)")
            #expect(try there.object()["project_id"] as? String == project.id.uuidString)
        }
    }

    @Test func refusesWhatItCannotDo() async throws {
        try await withProject { server, chat, project in
            let to = #"{"project_id":"\#(project.id.uuidString)"}"#
            let wanted: [(UUID, String, Int, String)] = [
                (chat.id, "{}", 400, "invalid_request"),
                (chat.id, "nope", 400, "invalid_request"),
                (chat.id, #"{"project_id":"x"}"#, 400, "invalid_request"),
                (chat.id, #"{"project_id":1}"#, 400, "invalid_request"),
                (chat.id, #"{"project_id":null,"confirm":"yes"}"#, 400, "invalid_request"),
                (chat.id, #"{"project_id":null,"digest":1}"#, 400, "invalid_request"),
                (chat.id, #"{"project_id":"\#(UUID().uuidString)"}"#, 404, "project_not_found"),
                (UUID(), to, 404, "chat_not_found"),
            ]
            for (id, body, status, code) in wanted {
                let answer = try await put(server, id, body)
                #expect(answer.status == status && answer.text.contains("\"\(code)\""), "\(body): \(answer.text)")
            }
            #expect(ChatSessionsManager.shared.session(for: chat.id)?.projectId == nil)
            // Only the status is logged, not even why.
            let rows = InsightsService.shared.logs.filter { $0.path == "/chats/\(chat.id.uuidString)/project" }
            #expect(rows.count == 7)
            for row in rows {
                #expect(!"\(row)".contains("project_not_found") && !"\(row)".contains("invalid_request"))
            }
        }
    }

    @Test func foldersAreNeverShownAsPaths() {
        #expect(ParityFolder(path: nil) == nil && ParityFolder(path: "") == nil)
        func names(_ path: String) -> [String?] { [ParityFolder(path: path)?.name, ParityFolder(path: path)?.hint] }
        #expect(names("/Users/someone/Code/atlas") == ["atlas", "Code/atlas"])
        #expect(names("/Users/someone") == ["someone", "someone"], "both names would be the whole path")
        #expect(names("/") == ["/", "/"])
    }

    // MARK: - What a move changes

    /// Memory that is on and empty, for `body`.
    private func withMemory(_ body: @MainActor () async throws -> Void) async throws {
        MemoryConfigurationStore.invalidateCache()
        MemoryDatabase.shared.close()
        try MemoryDatabase.shared.openInMemory()
        defer {
            MemoryDatabase.shared.close()
            MemoryConfigurationStore.invalidateCache()
        }
        MemoryConfigurationStore.save(.default)
        try await body()
    }

    private func codes(_ answer: Routes.Response) throws -> [String] {
        let error = try #require(try answer.object()["error"] as? [String: Any])
        #expect(answer.status == 409 && error["code"] as? String == "confirmation_required", "\(answer.text)")
        return try #require(error["confirm"] as? [String])
    }

    @Test func asksBackForExactlyWhatChanges() async throws {
        try await withProject { server, chat, project in
            try await withMemory {
                let id = project.id.uuidString
                func into(_ confirm: String = "") async throws -> Routes.Response {
                    try await put(server, chat.id, #"{"project_id":"\#(id)"\#(confirm)}"#)
                }
                @MainActor func change(_ edit: (inout Project) -> Void) {
                    var plain = Project(id: project.id, name: project.name)
                    edit(&plain)
                    ProjectManager.shared.update(plain)
                }
                change { $0.instructions = "Be brief" }
                #expect(try codes(try await into()) == ["project_instructions", "project_shares_chat"])
                change { $0.knowledgeCollectionIds = [UUID()] }
                #expect(try codes(try await into()) == ["project_knowledge", "project_shares_chat"])
                change { $0.folderPath = "/Users/someone/Code/atlas" }
                #expect(try codes(try await into()) == ["project_shares_chat", "project_folder"])
                change { $0.folderBookmark = Data([1]) }
                #expect(try codes(try await into()) == ["project_shares_chat", "project_folder"])
                change {
                    $0.instructions = "Be brief"; $0.folderPath = "/a/b/c"
                }
                let all = ["project_instructions", "project_shares_chat", "project_folder"]
                let asked = try await into()
                #expect(try codes(asked) == all)
                // Agreeing to one is not agreeing to the other.
                let digest = try #require((try asked.object()["error"] as? [String: Any])?["digest"] as? String)
                #expect(try codes(try await into(#","confirm":["project_folder"],"digest":"\#(digest)""#)) == all)
                let everything = #","confirm":["project_folder","project_shares_chat","project_instructions","other"]"#
                #expect(try codes(try await into(everything)) == all, "without what it was about")
                #expect(
                    ChatSessionsManager.shared.session(for: chat.id)?.projectId == nil && chat.session.projectId == nil
                )
                let agreed = try await into(everything + #","digest":"\#(digest)""#)
                #expect(agreed.status == 200)
                #expect(try await into().status == 200, "it is there already")
                #expect(try await put(server, chat.id, #"{"project_id":null}"#).status == 200, "leaving needs none")

                change { $0.instructions = "  \n" }
                #expect(try codes(try await into()) == ["project_shares_chat"], "all that is said is remembered")
                try MemoryDatabase.shared.insertTranscriptTurn(
                    agentId: MemoryNamespace.project(project.id).key,
                    conversationId: "other chat",
                    chunkIndex: 0,
                    role: "user",
                    content: "remembered",
                    tokenCount: 1
                )
                #expect(try codes(try await into()) == ["project_memory", "project_shares_chat"])
                MemoryDatabase.shared.close()
                #expect(
                    try codes(try await into()) == ["project_memory", "project_shares_chat"],
                    "it can't be told, so it is said"
                )
                var off = MemoryConfiguration.default
                off.enabled = false
                MemoryConfigurationStore.save(off)
                #expect(try await into().status == 200, "nothing changes")
            }
        }
    }

    /// The person agrees to what is in the project, not to a kind of thing.
    @Test func agreeingCoversWhatWasShown() async throws {
        try await withProject { server, chat, project in
            func ask() async throws -> Routes.Response {
                try await put(server, chat.id, #"{"project_id":"\#(project.id.uuidString)"}"#)
            }
            @MainActor func change(_ edit: (inout Project) -> Void) {
                guard var changed = ProjectManager.shared.project(for: project.id) else { return }
                edit(&changed)
                ProjectManager.shared.update(changed)
            }
            change { $0.knowledgeCollectionIds = [UUID()] }
            let edits: [(inout Project) -> Void] = [
                { $0.instructions = "secret instructions, others" }, { $0.knowledgeCollectionIds = [UUID()] },
                { $0.folderPath = "/Users/someone/Other/atlas" }, { $0.folderBookmark = Data([2]) },
                { $0.name += " renamed" },
            ]
            for (index, edit) in edits.enumerated() {
                let shown = try await ask()
                #expect(!shown.text.contains("secret") && !shown.text.contains("someone"))
                change(edit)
                let late = try await put(server, chat.id, try Self.agreement(to: shown, project))
                #expect(late.status == 409 && late.text.contains("confirmation_required"), "\(index): \(late.text)")
            }
            // For this chat only.
            let other = ChatSessionData(title: "Other", turns: [ChatTurnData(role: .user, content: "hi")])
            ChatSessionsManager.shared.save(other)
            let agreement = try Self.agreement(to: try await ask(), project)
            #expect(try await put(server, other.id, agreement).status == 409)
            #expect(try await put(server, chat.id, agreement).status == 200)
        }
    }

    @Test func aChatDeletedMeanwhileIsNotFound() async throws {
        try await withProject { _, _, project in
            let gone = ChatSessionData(title: "Gone", turns: [])
            for to in ["null", "\"\(project.id.uuidString)\""] {
                let reply = PhoneChat.Answer(
                    await ChatProjectsFeature.move(gone, body: Data(#"{"project_id":\#(to)}"#.utf8))
                )
                #expect(reply.status == 404 && reply.code == "chat_not_found", "\(to)")
            }
        }
    }

    @Test func aChatOnAnotherRuntimeGetsNothingToRead() async throws {
        try await withProject { _, _, project in
            var agent = Agent(name: "Coder", autonomousExec: AutonomousExecConfig(enabled: false))
            agent.runtime = .harness(UUID())
            AgentManager.shared.add(agent)
            var full = project
            full.knowledgeCollectionIds = [UUID()]
            var chat = ChatSessionData(title: "x", turns: [])
            #expect(ChatProjectsFeature.changes(by: full, in: chat, memory: .filled).count == 5)
            chat.agentId = agent.id
            #expect(ChatProjectsFeature.changes(by: full, in: chat, memory: .filled) == [.sharesChat, .folder])
            #expect(ChatProjectsFeature.changes(by: full, in: chat, memory: .empty) == [.sharesChat, .folder])
            #expect(ChatProjectsFeature.changes(by: full, in: chat, memory: .off) == [.folder])
            _ = await AgentManager.shared.delete(id: agent.id)
        }
    }

    @Test func aMoveLeavesFolderSandboxAndPermissionsAlone() async throws {
        try await withProject { server, chat, project in
            let agent = Agent(
                name: "Mover",
                agentAddress: "test-parity-mover",
                autonomousExec: AutonomousExecConfig(enabled: true)
            )
            AgentManager.shared.add(agent)
            var stored = ChatSessionData(
                title: "Mine",
                turns: [ChatTurnData(role: .user, content: "hi")],
                agentId: agent.id
            )
            stored.folderPath = "/Users/someone/Mine"
            ChatSessionsManager.shared.save(stored)
            let before = try JSONEncoder.osaurusCanonical().encode(
                try #require(AgentManager.shared.agent(for: agent.id))
            )

            #expect(try await agree(server, stored.id, project).status == 200)
            #expect(try await agree(server, chat.id, project).status == 200)
            try await waitUntil { await ChatSessionStore.loadAsync(id: stored.id)?.projectId == project.id }

            let after = try JSONEncoder.osaurusCanonical().encode(
                try #require(AgentManager.shared.agent(for: agent.id))
            )
            #expect(after == before, "sandbox, tool permissions and everything else of the agent")
            #expect(AgentManager.shared.agent(for: agent.id)?.autonomousExec?.enabled == true)
            let moved = try #require(await ChatSessionStore.loadAsync(id: stored.id))
            #expect(moved.projectId == project.id && moved.folderPath == stored.folderPath && moved.agentId == agent.id)
            #expect(chat.session.projectId == project.id && !chat.session.folderState.hasSelection)
            _ = await AgentManager.shared.delete(id: agent.id)
        }
    }

    @Test func aChatOthersWriteInNeverGetsAProject() async throws {
        try await withProject { server, _, project in
            func chat(
                _ source: SessionSource,
                _ kind: EventSourceKind? = nil,
                key: String? = nil,
                plugin: String? = nil
            ) -> ChatSessionData {
                var chat = ChatSessionData(
                    title: "x",
                    turns: [ChatTurnData(role: .user, content: "hi")],
                    source: source
                )
                (chat.automationKind, chat.externalSessionKey, chat.sourcePluginId) = (kind, key, plugin)
                return chat
            }
            let open = [
                chat(.channel, key: "agent-channel:1"), chat(.plugin, plugin: "telegram"), chat(.webhook), chat(.email),
                chat(.http, key: HTTPHandler.dispatchSessionKey("s", audience: "0xpeer", keyNonce: "n")),
                chat(.delegation), chat(.delegation, key: AgentDelegationDispatcher.externalSessionKey(for: UUID())),
                chat(.chat, plugin: "telegram"), chat(.automation), chat(.automation, .email),
                chat(.automation, .webhook), chat(.automation, .channelMessage), chat(.automation, .app),
                chat(.automation, .rss), chat(.automation, .sse), chat(.workspace),
            ]
            for one in open {
                #expect(
                    !ChatProjectsFeature.isOwnersAlone(one),
                    "\(one.source) \(String(describing: one.automationKind))"
                )
            }
            let own = [
                chat(.chat), chat(.chat, key: RemoteSessionContinuation.phoneChatKey), chat(.http), chat(.imported),
                // The phone's own dispatches: the owner's key leaves the session key as it is.
                chat(.http, key: HTTPHandler.dispatchSessionKey("s", audience: nil, keyNonce: "n")),
                chat(.automation, .schedule), chat(.automation, .folder), chat(.selfSchedule),
            ]
            for one in own { #expect(ChatProjectsFeature.isOwnersAlone(one), "\(one.source)") }

            // A peer that sent no session key can still read the task.
            let task = chat(.http)
            HTTPHandler.DispatchTaskOwnership.shared.record(taskId: task.id, audience: "0xpeer", keyNonce: "n")
            defer { HTTPHandler.DispatchTaskOwnership.shared.removeAll() }
            #expect(!ChatProjectsFeature.isOwnersAlone(task))

            for var one in open.prefix(2) + [task] {
                ChatSessionsManager.shared.save(one)
                let to = #"{"project_id":"\#(project.id.uuidString)"}"#
                let refused = try await put(server, one.id, to)
                #expect(refused.status == 409 && refused.text.contains("chat_open_to_others"), "\(refused.text)")
                #expect(ChatSessionsManager.shared.session(for: one.id)?.projectId == nil)
                // One moved on the Mac can be taken out.
                one.projectId = project.id
                ChatSessionsManager.shared.setProject(id: one.id, projectId: project.id)
                #expect(try await put(server, one.id, #"{"project_id":null}"#).status == 200)
            }
        }
    }

    @Test func aMoveIsAnEvent() async throws {
        try await withProject { _, chat, project in
            let (hub, receiver) = (ChatEventHub.shared, EventRecorder())
            let session = try #require(await ChatMessagesAPI.chat(chat.id))
            let token = try #require(hub.reserve(chat.id))
            await ChatEventWatcher.shared.follow(session, token: token, receiver: receiver, lastEventId: nil)
            await hub.drain()
            #expect(receiver.events.first?.data["project_id"] is NSNull)
            // On the Mac, which reports it to nobody.
            ChatSessionsManager.shared.setProject(id: chat.id, projectId: project.id)
            try await waitUntil { receiver.events.contains { $0.name == "project" } }
            let event = receiver.events.first { $0.name == "project" }
            #expect(event?.data["project_id"] as? String == project.id.uuidString)
            hub.leave(chat.id, token: token)
            ChatEventWatcher.shared.chatDeleted(chat.id)
        }
    }

    @Test func folderIdsHideThePathAndSurviveARelaunch() async throws {
        try await LockableKeychain.run { keychain in
            ParityItemIds._forgetKeyForTesting()
            defer { ParityItemIds._forgetKeyForTesting() }
            let id = try #require(ParityItemIds.folder(path: "/a/b"))
            #expect(ParityItemIds.folder(path: "/a/b/") == id && ParityItemIds.folder(path: "/a/c") != id)
            ParityItemIds._forgetKeyForTesting()
            #expect(ParityItemIds.folder(path: "/a/b") == id)
            ParityItemIds._forgetKeyForTesting()
            keychain.isLocked = true
            #expect(
                ParityItemIds.folder(path: "/a/b") == nil && ParityFolder(path: "/a/b")?.object["folder_id"] is NSNull
            )
            keychain.isLocked = false
            #expect(ParityItemIds.folder(path: "/a/b") == id)
            keychain.replaceAll([:])
            ParityItemIds._forgetKeyForTesting()
            #expect(ParityItemIds.folder(path: "/a/b") != id, "another Mac's key makes other ids")
        }
    }
}
