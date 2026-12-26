//
//  ChatProjectsFeature.swift
//  osaurus
//
//  `GET /projects` and `PUT /chats/{id}/project`: which projects there are,
//  and moving a chat into one or out of it, as the sidebar does. A project's
//  instructions, knowledge and folder path are never sent; making and
//  changing projects stays on the Mac.
//
//  A move never changes the chat's folder, its agent or the agent's sandbox
//  and permissions. What it does change is asked back first (`Change`), and a
//  chat that people outside may write in never gets into a project here.
//

import Foundation

enum ChatProjectsFeature {
    static let feature = ParityFeature(
        flag: "chat_projects",
        needsMessageQueue: false,
        routes: [
            ParityRoute(.GET, "/projects") { _ in await list() },
            .chat(.PUT, "project") { chat, request in await move(chat, body: request.body) },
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
                "folder": ChatMessagesAPI.orNull(ParityFolder(path: item.project.folderPath)?.object),
                "chat_count": item.chats,
                "updated_at": ChatMetadataListing.formatDate(item.project.updatedAt),
            ]
        }
        return .json(["projects": rows])
    }

    // MARK: - Moving

    /// What moving a chat into a project changes, as the codes of
    /// `confirmation_required`.
    enum Change: String, CaseIterable {
        /// The project's instructions join the chat's system prompt.
        case instructions = "project_instructions"
        /// The agent may search and read collections it was not given.
        case knowledge = "project_knowledge"
        /// The chat recalls what the project's other chats left in memory.
        case memory = "project_memory"
        /// New chats begun on the Mac from this one open the project's
        /// folder, which also turns their agent's sandbox off.
        case folder = "project_folder"
    }

    /// `remembers`: the project's shared memory holds something.
    @MainActor
    static func changes(by project: Project, in chat: ChatSessionData, remembers: Bool) -> [Change] {
        let agentId = chat.agentId ?? Agent.defaultId
        // A chat on another runtime gets none of the project's context.
        let isNative = AgentManager.shared.effectiveHarness(for: agentId) == nil
        // A collection that is off now still counts: it can be turned on.
        let granted = Set(AgentManager.shared.effectiveKnowledgeCollections(for: agentId).map(\.id))
        return Change.allCases.filter { change in
            switch change {
            case .instructions:
                return isNative && !project.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .knowledge: return isNative && !granted.isSuperset(of: project.knowledgeCollectionIds)
            case .memory: return isNative && remembers
            case .folder: return project.folderBookmark != nil || ParityFolder(path: project.folderPath) != nil
            }
        }
    }

    /// Whether the project's shared memory holds anything; true when that
    /// can't be read. Blocks on the database: not for the main actor.
    private static func hasMemory(_ project: UUID) -> Bool {
        guard MemoryConfigurationStore.load().enabled else { return false }
        let key = MemoryNamespace.project(project).key
        guard let counts = try? MemoryDatabase.shared.projectNamespaceCounts() else { return true }
        return counts.contains { $0.namespaceKey == key && $0.count > 0 }
    }

    /// Whether only the owner writes in the chat. The next message of a
    /// channel, plugin, webhook or mail runs in the same stored chat, and its
    /// sender gets the answer, which could quote the project. Anything not
    /// known to be the owner's counts as open to others.
    static func isOwnersAlone(_ chat: ChatSessionData) -> Bool {
        guard chat.sourcePluginId == nil, chat.workspace == nil else { return false }
        switch chat.source {
        case .chat, .imported, .delegation, .schedule, .watcher, .selfSchedule: return true
        // With a key of its own a paired peer can carry it on.
        case .http: return chat.externalSessionKey == nil
        case .automation:
            switch chat.automationKind {
            case .schedule, .folder, .runFailed, .macApp: return true
            case .webhook, .rss, .sse, .app, .email, .channelMessage, nil: return false
            }
        case .plugin, .channel, .webhook, .email, .workspace: return false
        }
    }

    private static func move(_ chat: ChatSessionData, body: Data) async -> ChatsAPI.Reply {
        let invalid = ChatMessagesAPI.Refusal.invalid(
            "Expected {\"project_id\": \"<project id>\" or null, \"confirm\"?: [\"<code>\"]}."
        ).reply
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
            let raw = object["project_id"]
        else { return invalid }
        var confirmed: Set<String> = []
        if let given = object["confirm"], !(given is NSNull) {
            guard let codes = given as? [String] else { return invalid }
            confirmed = Set(codes)
        }
        if raw is NSNull { return await put(chat, into: nil, confirmed: confirmed, remembers: false) }
        guard let project = (raw as? String).flatMap(UUID.init(uuidString:)) else { return invalid }
        return await put(chat, into: project, confirmed: confirmed, remembers: hasMemory(project))
    }

    /// The checks and the move are one step on the main thread, so what was
    /// confirmed is what happens.
    @MainActor
    private static func put(
        _ asked: ChatSessionData,
        into projectId: UUID?,
        confirmed: Set<String>,
        remembers: Bool
    ) -> ChatsAPI.Reply {
        let manager = ChatSessionsManager.shared
        var chat = manager.session(for: asked.id) ?? asked
        if let projectId {
            guard let project = ProjectManager.shared.project(for: projectId) else {
                return ChatMessagesAPI.Refusal(
                    status: .notFound,
                    code: "project_not_found",
                    message: "No project with that id."
                ).reply
            }
            if chat.projectId != projectId {
                guard isOwnersAlone(chat) else {
                    return ChatMessagesAPI.Refusal(
                        status: .conflict,
                        code: "chat_open_to_others",
                        message: "Others can write in this chat, and its answers could show them the project."
                    ).reply
                }
                let changes = changes(by: project, in: chat, remembers: remembers).map(\.rawValue)
                if !confirmed.isSuperset(of: changes) {
                    return .confirmationRequired(
                        "Moving the chat into this project changes what its agent reads or where later chats work.",
                        ["confirm": changes]
                    )
                }
            }
        }
        manager.setProject(id: chat.id, projectId: projectId)
        // Every open copy: the next save of one with the old project would
        // put it back.
        for session in ChatReplies.sessions(of: chat.id) where session.projectId != projectId {
            session.projectId = projectId
        }
        ChatWindowManager.shared.syncOpenSessions(id: chat.id) { _ in }
        ChatEventWatcher.shared.sample(chat.id)
        chat = manager.session(for: chat.id) ?? chat
        chat.projectId = projectId
        return .json(ChatsAPI.row(for: chat))
    }
}
