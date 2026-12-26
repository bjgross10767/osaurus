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
            for _ in 0 ..< 2 {
                let moved = try await put(server, chat.id, #"{"project_id":"\#(project.id.uuidString.lowercased())"}"#)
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

    @Test func refusesWhatItCannotDo() async throws {
        try await withProject { server, chat, project in
            let to = #"{"project_id":"\#(project.id.uuidString)"}"#
            let wanted: [(UUID, String, Int, String)] = [
                (chat.id, "{}", 400, "invalid_request"),
                (chat.id, "nope", 400, "invalid_request"),
                (chat.id, #"{"project_id":"x"}"#, 400, "invalid_request"),
                (chat.id, #"{"project_id":1}"#, 400, "invalid_request"),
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
            #expect(rows.count == 5)
            for row in rows {
                #expect(!"\(row)".contains("project_not_found") && !"\(row)".contains("invalid_request"))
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
                ParityItemIds.folder(path: "/a/b") == nil && ParityFolder(path: "/a/b").object["folder_id"] is NSNull
            )
            keychain.isLocked = false
            #expect(ParityItemIds.folder(path: "/a/b") == id)
            keychain.replaceAll([:])
            ParityItemIds._forgetKeyForTesting()
            #expect(ParityItemIds.folder(path: "/a/b") != id, "another Mac's key makes other ids")
        }
    }
}
