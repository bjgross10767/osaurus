//
//  ChatProjectsFeature.swift
//  osaurus
//
//  `GET /projects` and `PUT /chats/{id}/project`: which projects there are,
//  and moving a chat into one or out of it, as the sidebar does. A project's
//  instructions, knowledge and folder path are never sent; making and
//  changing projects stays on the Mac.
//

import Foundation

enum ChatProjectsFeature {
    static let feature = ParityFeature(
        flag: "chat_projects",
        routes: [
            ParityRoute(.GET, "/projects") { _ in await list() },
            .chat(.PUT, "project") { chat, request in await move(chat.id, body: request.body) },
        ],
        events: ChatEventSource(
            state: { chat, _ in ["project_id": ChatMessagesAPI.orNull(chat.projectId?.uuidString)] },
            events: { _, _, new in [.init(name: "project", data: new)] }
        )
    )

    private struct Listed: Sendable {
        let project: Project
        let agent: UUID?
        let chats: Int
    }

    private static func list() async -> ChatsAPI.Reply {
        let listed = await MainActor.run {
            // The Mac's own count: chats that aren't archived.
            let chats = ChatSessionsManager.shared.sessions.filter { !$0.archived }
            return ProjectManager.shared.projects.map { project in
                Listed(
                    project: project,
                    agent: project.defaultAgentId.flatMap { AgentManager.shared.agent(for: $0)?.id },
                    chats: chats.filter { $0.projectId == project.id }.count
                )
            }
        }
        let rows = listed.map { item -> [String: Any] in
            [
                "project_id": item.project.id.uuidString,
                "name": item.project.name,
                "default_agent_id": ChatMessagesAPI.orNull(item.agent?.uuidString),
                "folder": item.project.folderPath.map { ParityFolder(path: $0).object as Any } ?? NSNull(),
                "chat_count": item.chats,
                "updated_at": ChatMetadataListing.formatDate(item.project.updatedAt),
            ]
        }
        return .json(["projects": rows])
    }

    @MainActor
    private static func move(_ id: UUID, body: Data) -> ChatsAPI.Reply {
        let invalid = ChatMessagesAPI.Refusal.invalid("Expected {\"project_id\": \"<project id>\" or null}.").reply
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
            let raw = object["project_id"]
        else { return invalid }
        var project: UUID?
        if !(raw is NSNull) {
            guard let named = (raw as? String).flatMap(UUID.init(uuidString:)) else { return invalid }
            guard ProjectManager.shared.project(for: named) != nil else {
                return ChatMessagesAPI.Refusal(
                    status: .notFound,
                    code: "project_not_found",
                    message: "No project with that id."
                ).reply
            }
            project = named
        }
        let manager = ChatSessionsManager.shared
        manager.setProject(id: id, projectId: project)
        // Every open copy: the next save of one with the old project would
        // put it back.
        for session in ChatReplies.sessions(of: id) where session.projectId != project { session.projectId = project }
        ChatWindowManager.shared.syncOpenSessions(id: id) { _ in }
        ChatEventWatcher.shared.sample(id)
        guard let chat = manager.session(for: id) else { return ChatMessagesAPI.Refusal.chatNotFound.reply }
        return .json(ChatsAPI.row(for: chat))
    }
}
