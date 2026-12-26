//
//  ChatTodoFeature.swift
//  osaurus
//
//  A chat's checklist, as `todo` in `GET /chats/{id}` and in the event
//  stream. It is read from the transcript, never from `AgentTodoStore`: that
//  forgets it at quit and keeps it when the turns that made it are removed.
//  Native chats only; a chat on another runtime has none.
//

import Foundation

enum ChatTodoFeature {
    static let maxItems = 100
    static let maxTextLength = 500

    static let feature = ParityFeature(
        flag: "chat_todo",
        needsMessageQueue: false,
        detailFields: { chat in
            let list = await ChatTodoLists.shared.load(chat)
            // The Keychain is only read when there is something to mask.
            guard list != nil else { return ["todo": NSNull()] }
            let secrets = await ChatsAPI.storedSecrets(agentId: chat.agentId ?? Agent.defaultId)
            // Left out, not null: there is a list, but it can't be masked.
            return secrets.isComplete ? ["todo": object(list, mask: ToolDetailMask(secrets: secrets.values))] : [:]
        },
        events: ChatEventSource(
            prepare: { chat in _ = await ChatTodoLists.shared.load(chat) },
            state: { chat, secrets in
                let lists = ChatTodoLists.shared
                return ["todo": object(lists.current(chat), mask: lists.mask(for: secrets))]
            },
            events: { _, _, new in [.init(name: "todo", data: new)] }
        )
    )

    /// One `todo` call.
    struct Call: Equatable, Sendable {
        var arguments: String
        var result: String?
        var at: Date?
    }

    struct List: Equatable, Sendable {
        var items: [AgentTodoItem]
        var updatedAt: Date?
    }

    /// The list of a call the tool accepted, else nil.
    static func list(from call: Call) -> List? {
        guard let result = call.result, !ToolEnvelope.isError(result),
            let arguments = (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) as? [String: Any],
            let markdown = arguments["markdown"] as? String
        else { return nil }
        let items = AgentTodo.parse(markdown).items
        return items.isEmpty ? nil : List(items: items, updatedAt: call.at)
    }

    /// The last list in a transcript, stored or live. `parse` gets each call
    /// with a name of its own.
    static func list<Turn: ChecklistTurn>(
        in turns: [Turn],
        parse: (Call, String) -> List? = { call, _ in list(from: call) }
    ) -> List? {
        // From the end: a call's result is the nearest after it, as some
        // models use the same call ids in every turn.
        var results: [String: Turn] = [:]
        for turn in turns.reversed() {
            if turn.role == .tool, let id = turn.toolCallId { results[id] = turn }
            guard turn.role == .assistant else { continue }
            for call in (turn.toolCalls ?? []).reversed() where call.function.name == "todo" {
                let answer = results[call.id]
                let made = Call(
                    arguments: call.function.arguments,
                    result: turn.toolResults[call.id] ?? answer?.content,
                    at: answer?.writtenAt ?? turn.writtenAt
                )
                if let list = parse(made, "\(turn.id)/\(call.id)") { return list }
            }
        }
        return nil
    }

    static func object(_ list: List?, mask: ToolDetailMask) -> Any {
        guard let list else { return NSNull() }
        var truncated = list.items.count > maxItems
        let items = list.items.prefix(maxItems).enumerated().map { index, item -> [String: Any] in
            // Masked before it is cut, so no secret is left cut in half.
            let cut = mask.cut(SyncHostPaths.relativeToDataFolder(item.text), to: 4 * maxTextLength)
            let text = cut.text
            if cut.truncated || text.count > maxTextLength { truncated = true }
            return [
                "id": String(index + 1),
                "text": String(text.prefix(maxTextLength)),
                "status": item.isDone ? "completed" : "pending",
            ]
        }
        return [
            "items": items,
            "updated_at": ChatMessagesAPI.orNull(list.updatedAt.map(ChatMetadataListing.formatDate)),
            "truncated": truncated,
        ]
    }
}

/// What the checklist needs of a turn, stored (`ChatTurnData`) or live.
protocol ChecklistTurn {
    var id: UUID { get }
    var role: MessageRole { get }
    var toolCalls: [ToolCall]? { get }
    var toolResults: [String: String] { get }
    var toolCallId: String? { get }
    var content: String { get }
    var writtenAt: Date? { get }
}

extension ChatTurnData: ChecklistTurn {
    var writtenAt: Date? { createdAt }
}

extension ChatTurn: ChecklistTurn {
    var writtenAt: Date? { createdAt }
}

/// The lists of the chats someone follows: looking at one must not wait, and
/// a closed chat's transcript is on disk.
@MainActor
final class ChatTodoLists {
    static let shared = ChatTodoLists()

    private struct Stored {
        /// The chat's `updatedAt` the list belongs to.
        var version: Date
        var list: ChatTodoFeature.List?
    }

    /// The last call that made a list, so it is parsed once.
    private struct Parsed {
        var call: ChatTodoFeature.Call
        var list: ChatTodoFeature.List?
    }

    private static let maxChats = 32
    private var stored: [UUID: Stored] = [:]
    private var parsed: [String: Parsed] = [:]
    private var loading: Set<UUID> = []

    private static let maxMasks = 8
    private(set) var masks: [(secrets: [String: String], mask: ToolDetailMask)] = []

    /// The mask for exactly these secrets, made once: a followed chat is
    /// looked at ten times a second.
    func mask(for secrets: [String: String]) -> ToolDetailMask {
        if let known = masks.first(where: { $0.secrets == secrets }) { return known.mask }
        let mask = ToolDetailMask(secrets: secrets)
        if masks.count >= Self.maxMasks { masks.removeAll() }
        masks.append((secrets, mask))
        return mask
    }

    func load(_ chat: ChatSessionData) async -> ChatTodoFeature.List? {
        if hasNoList(chat) { return nil }
        if let session = openSession(chat.id) { return list(in: session) }
        var turns = chat.turns
        var version = chat.updatedAt
        // Lists of chats carry no turns.
        if turns.isEmpty, let full = await ChatSessionStore.loadAsync(id: chat.id) {
            (turns, version) = (full.turns, full.updatedAt)
        }
        let list = ChatTodoFeature.list(in: turns)
        if stored.count >= Self.maxChats, stored[chat.id] == nil { stored.removeAll() }
        stored[chat.id] = Stored(version: version, list: list)
        return list
    }

    /// What is known now. A closed chat that changed is read again, and its
    /// list shows at a later look.
    func current(_ chat: ChatSessionData) -> ChatTodoFeature.List? {
        if hasNoList(chat) { return nil }
        if let session = openSession(chat.id) {
            let list = list(in: session)
            stored[chat.id] = Stored(version: chat.updatedAt, list: list)
            return list
        }
        let known = stored[chat.id]
        if known?.version != chat.updatedAt, loading.insert(chat.id).inserted {
            Task { @MainActor in
                // Metadata only: the transcript may have grown since.
                var bare = chat
                bare.turns = []
                _ = await load(bare)
                stored[chat.id]?.version = chat.updatedAt
                loading.remove(chat.id)
            }
        }
        return known?.list
    }

    private func hasNoList(_ chat: ChatSessionData) -> Bool {
        AgentManager.shared.effectiveHarness(for: chat.agentId ?? Agent.defaultId) != nil
    }

    /// A copy whose turns are all here.
    private func openSession(_ chat: UUID) -> ChatSession? {
        let sessions = ChatReplies.sessions(of: chat).filter { !$0.isHydratingTranscript && !$0.turns.isEmpty }
        return sessions.first { $0.hasRunUnderWay || $0.isStreaming } ?? sessions.first
    }

    private func list(in session: ChatSession) -> ChatTodoFeature.List? {
        ChatTodoFeature.list(in: session.turns, parse: parse)
    }

    private func parse(_ call: ChatTodoFeature.Call, _ id: String) -> ChatTodoFeature.List? {
        if let known = parsed[id], known.call == call { return known.list }
        let list = ChatTodoFeature.list(from: call)
        if parsed.count >= 256 { parsed.removeAll() }
        parsed[id] = Parsed(call: call, list: list)
        return list
    }
}
