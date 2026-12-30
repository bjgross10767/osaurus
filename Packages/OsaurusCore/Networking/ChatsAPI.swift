//
//  ChatsAPI.swift
//  osaurus
//
//  The per-chat routes beside `GET /chats` (`ChatMetadataListing`), for the
//  owner's own devices and tools:
//
//  - `GET /chats/{id}`: the chat row plus its turns, newest first, paged.
//  - `GET /chats/{id}/turns/{turn}/images/{n}`: one image a turn carries.
//  - `PATCH /chats/{id}`: title, archived, pinned, as the sidebar sets them.
//  - `DELETE /chats/{id}`: the sidebar's Delete.
//  - `POST /chats/{id}/truncate`: drops a turn and everything after it.
//  - `GET /chats/{id}/context`: the Sync `context-usage/1` record.
//  - `/chats/{id}/messages`, `/events` and `/stop`: see `ChatMessagesAPI`.
//  - The routes of the phone's features: see `ParityFeatures`.
//
//  Turns carry their text, tool calls as labels (name and status) and image
//  references. `detail=full` adds thinking, tool arguments and output (more:
//  `ChatToolDetailsFeature`) and
//  attached documents' text, each capped, with the agent's secrets masked
//  (`ToolDetailMask`). Never encrypted reasoning, folder or attachment
//  paths. A page stops at `maxResponseBytes`. `HTTPHandler` authenticates
//  the caller (the owner's all-agents key only) and hands the request here;
//  this file parses it, does the work through the same managers the app's
//  own UI uses, and shapes the reply.
//

import Foundation
import NIOHTTP1

enum ChatsAPI {
    static let defaultTurnLimit = 50
    static let maxTurnLimit = 200
    /// The most turns one `detail=full` page carries; a larger `limit` is
    /// clamped to it.
    static let maxFullTurnLimit = 20
    /// The most tool calls, and the most documents, one `detail=full` turn
    /// carries; the turn's `truncated` says when either list was cut.
    static let maxFullToolCalls = 50
    static let maxFullDocuments = 50
    /// About the most bytes of turns one page carries. The page stops before
    /// the turn that would pass it (never before its first turn) and
    /// `next_before` resumes from there.
    static let maxResponseBytes = 8 * 1024 * 1024
    static let maxTitleLength = 200
    /// The most UTF-8 bytes one `detail=full` text (thinking, tool
    /// arguments, tool output, document text) carries.
    static let maxFullTextBytes = 64 * 1024

    enum Route: Equatable {
        case detail(UUID)
        case update(UUID)
        case delete(UUID)
        case truncate(UUID)
        case context(UUID)
        case image(chat: UUID, turn: UUID, index: Int)
        case messages(UUID)
        case postMessage(UUID)
        case deleteMessage(chat: UUID, client: UUID)
        case events(UUID)
        case stop(UUID)
        case feature(ParityRoute, ids: [String])
    }

    /// A finished response: status, content type and body bytes. An
    /// `Error` so parsers can return a ready refusal as their failure.
    struct Reply: Error {
        let status: HTTPResponseStatus
        let contentType: String
        let body: Data
        /// What a client that saves the body calls the file.
        var filename: String?

        static let jsonType = "application/json; charset=utf-8"

        static func json(_ object: Any, status: HTTPResponseStatus = .ok) -> Reply {
            let data =
                (try? JSONSerialization.data(withJSONObject: object, options: .osaurusCanonical)) ?? Data("{}".utf8)
            return Reply(status: status, contentType: jsonType, body: data)
        }

        static func error(_ status: HTTPResponseStatus, type: String, _ message: String) -> Reply {
            let body = HTTPHandler.errorBody(.openai(type: type), message: message)
            return Reply(status: status, contentType: jsonType, body: Data(body.utf8))
        }

        static func badRequest(_ message: String) -> Reply {
            error(.badRequest, type: "invalid_request_error", message)
        }

        static func notFound(_ message: String) -> Reply {
            error(.notFound, type: "not_found_error", message)
        }

        static let noContent = Reply(status: .noContent, contentType: jsonType, body: Data())
    }

    // MARK: - Routing

    /// The parts of a chat `ChatMessagesAPI` serves.
    private static let liveRoutes: Set<String> = ["messages", "events", "stop"]

    /// The route for a normalized path under `/chats/` (no `/v1` or `/api`
    /// prefix, no query). A known shape with the wrong method is `405`; an
    /// unknown shape `404`; a malformed id `400`.
    static func route(method: HTTPMethod, path: String) -> Result<Route, Reply> {
        if let feature = ParityFeatures.route(method: method, path: path) { return feature }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2, parts[0] == "chats" else { return .failure(.notFound("Unknown chats route.")) }
        // Not told apart from a path that never existed.
        if parts.count > 2, liveRoutes.contains(parts[2]), !ChatMessagesAPI.isAvailable {
            return .failure(.notFound("Unknown chats route."))
        }
        let allowed: HTTPMethod
        switch parts.count {
        case 2:
            guard [.GET, .PATCH, .DELETE].contains(method) else { return .failure(methodNotAllowed(path)) }
            allowed = method
        case 3 where parts[2] == "context":
            allowed = .GET
        case 3 where parts[2] == "truncate":
            allowed = .POST
        case 3 where parts[2] == "messages" && (method == .GET || method == .POST):
            allowed = method
        case 3 where parts[2] == "messages" || parts[2] == "events":
            allowed = .GET
        case 3 where parts[2] == "stop":
            allowed = .POST
        case 4 where parts[2] == "messages":
            allowed = .DELETE
        case 6 where parts[2] == "turns" && parts[4] == "images":
            allowed = .GET
        default:
            return .failure(.notFound("Unknown chats route."))
        }
        guard method == allowed else { return .failure(methodNotAllowed(path)) }
        let isLive = parts.count > 2 && liveRoutes.contains(parts[2])
        guard let chatId = UUID(uuidString: parts[1]) else {
            if isLive { return .failure(ChatMessagesAPI.Refusal.invalid("The chat id must be a UUID.").reply) }
            return .failure(.badRequest("The chat id must be a UUID."))
        }
        switch (parts.count, method) {
        case (2, .GET): return .success(.detail(chatId))
        case (2, .PATCH): return .success(.update(chatId))
        case (2, _): return .success(.delete(chatId))
        case (3, .GET) where parts[2] == "messages": return .success(.messages(chatId))
        case (3, .GET) where parts[2] == "events": return .success(.events(chatId))
        case (3, _) where parts[2] == "messages": return .success(.postMessage(chatId))
        case (3, _) where parts[2] == "stop": return .success(.stop(chatId))
        case (4, _):
            guard let client = UUID(uuidString: parts[3]) else {
                return .failure(ChatMessagesAPI.Refusal.invalid("The client_message_id must be a UUID.").reply)
            }
            return .success(.deleteMessage(chat: chatId, client: client))
        case (3, .GET): return .success(.context(chatId))
        case (3, _): return .success(.truncate(chatId))
        default:
            guard let turnId = UUID(uuidString: parts[3]) else {
                return .failure(.badRequest("The turn id must be a UUID."))
            }
            guard let index = Int(parts[5]), index >= 0 else {
                return .failure(.badRequest("The image index must be a whole number from 0."))
            }
            return .success(.image(chat: chatId, turn: turnId, index: index))
        }
    }

    private static func methodNotAllowed(_ path: String) -> Reply {
        .error(.methodNotAllowed, type: "invalid_request_error", "\(path) does not accept this method.")
    }

    // MARK: - Turns

    struct Page: Equatable {
        var before: UUID?
        var limit = ChatsAPI.defaultTurnLimit
        /// `detail=full`: turns carry thinking, tool bodies and document text.
        var full = false
    }

    /// Parses `before` (a turn id), `limit` and `detail` (`full` or
    /// `default`). With `full`, `limit` is clamped to `maxFullTurnLimit`.
    /// Unknown parameters are ignored.
    static func parsePage(_ items: [String: String]) -> Result<Page, Reply> {
        var page = Page()
        if let raw = items["before"]?.trimmingCharacters(in: .whitespaces) {
            guard let id = UUID(uuidString: raw) else { return .failure(.badRequest("before must be a turn id.")) }
            page.before = id
        }
        if let raw = items["limit"]?.trimmingCharacters(in: .whitespaces) {
            guard let limit = Int(raw), (1 ... maxTurnLimit).contains(limit) else {
                return .failure(.badRequest("limit must be an integer from 1 to \(maxTurnLimit)."))
            }
            page.limit = limit
        }
        if let raw = items["detail"]?.trimmingCharacters(in: .whitespaces).lowercased() {
            switch raw {
            case "full": page.full = true
            case "default": page.full = false
            default: return .failure(.badRequest("detail must be full or default."))
            }
        }
        if page.full { page.limit = min(page.limit, maxFullTurnLimit) }
        return .success(page)
    }

    /// Whether a stored turn is one a client sees: tool results are folded
    /// into the call that made them, and system turns are the app's.
    static func isListed(_ turn: ChatTurnData) -> Bool {
        turn.role != .tool && turn.role != .system
    }

    /// `{"chat": row, "turns": [...], "next_before": id or null}`. Turns are
    /// newest first, listed turns only (`isListed`), at most `page.limit` and
    /// about `byteBudget` bytes of them. `mask` is for full-detail texts. Fails
    /// with `404` when `before` is not one of the listed turns.
    static func detailObject(
        session: ChatSessionData,
        page: Page,
        agents: ChatMetadataListing.Agents,
        replies: ChatReplies.Listing? = nil,
        extras: ChatRowExtras = .init(),
        traced: [UUID: [ChatToolCallRecord]] = [:],
        mask: ToolDetailMask = .none,
        byteBudget: Int = maxResponseBytes
    ) -> Result<[String: Any], Reply> {
        let results = toolResults(in: session.turns)
        let newestFirst = Array(session.turns.filter(isListed).reversed())
        guard let start = start(of: page, in: newestFirst) else {
            return .failure(.notFound("before is not a turn of this chat."))
        }
        let chat = ChatMetadataListing.row(for: session, agents: agents, replies: replies, extras: extras)
        var used = serializedSize(chat)
        var turns: [[String: Any]] = []
        var end = start
        while end < newestFirst.count, turns.count < page.limit {
            let turn = turnObject(
                newestFirst[end],
                chatId: session.id,
                toolResults: results,
                traced: traced[newestFirst[end].id] ?? [],
                full: page.full,
                mask: mask
            )
            let size = serializedSize(turn) + 1
            if !turns.isEmpty, used + size > byteBudget { break }
            used += size
            turns.append(turn)
            end += 1
        }
        let more = end < newestFirst.count
        return .success([
            "chat": chat,
            "turns": turns,
            // The last turn sent: the next page starts with the first one left out.
            "next_before": more && end > start ? newestFirst[end - 1].id.uuidString as Any : NSNull(),
        ])
    }

    private static func start(of page: Page, in newestFirst: [ChatTurnData]) -> Int? {
        guard let before = page.before else { return 0 }
        return newestFirst.firstIndex { $0.id == before }.map { $0 + 1 }
    }

    /// The results of native calls by call id, from the turns that hold them.
    static func toolResults(in turns: [ChatTurnData]) -> [String: String] {
        turns.reduce(into: [:]) { results, turn in
            if turn.role == .tool, let callId = turn.toolCallId { results[callId] = turn.content }
        }
    }

    /// The calls other runtimes made in the turns `page` can show.
    private static func tracedCalls(
        in session: ChatSessionData,
        page: Page,
        mask: ToolDetailMask
    ) async -> [UUID: [ChatToolCallRecord]] {
        let newestFirst = Array(session.turns.filter(isListed).reversed())
        guard let start = start(of: page, in: newestFirst) else { return [:] }
        return await ChatToolTraces.shared.calls(
            in: session.id,
            turns: newestFirst[start...].prefix(page.limit).filter { $0.role == .assistant }.map(\.id),
            detailed: 0 ..< (page.full ? maxFullToolCalls : 0),
            mask: mask
        )
    }

    /// One turn. Adding a field here is an API change: keep content to what
    /// the chat shows. Text goes out as Sync sends it
    /// (`SyncHostPaths.syncedContent`): a reply's paths into the data folder
    /// are relative, so no Mac path leaves. Tool arguments and output,
    /// thinking and document text only with `full`, cleaned the same way
    /// and capped (`cappedText`); tool arguments and output and thinking
    /// masked (`ToolDetailMask`). `traced` are the calls another runtime made, masked already.
    /// `tool_calls_total` counts them all. A full turn carries at most
    /// `maxFullToolCalls` calls and `maxFullDocuments` documents, and its
    /// `truncated` says when either was cut. A document whose blob hash is
    /// malformed is left out.
    static func turnObject(
        _ turn: ChatTurnData,
        chatId: UUID,
        toolResults: [String: String] = [:],
        traced: [ChatToolCallRecord] = [],
        full: Bool = false,
        mask: ToolDetailMask = .none
    ) -> [String: Any] {
        let calls = ChatToolDetailsFeature.Calls(native: turn.toolCalls ?? [], results: toolResults, traced: traced)
        let images: [[String: Any]] = SessionTurnImages.entries(for: turn).enumerated().map { index, image in
            let mime =
                image.mimeType ?? image.load().map(SessionTurnImages.mimeType(forData:)) ?? "application/octet-stream"
            return [
                "index": index,
                "mime": mime,
                "size": image.byteCount,
                "url": imagePath(chatId: chatId, turnId: turn.id, index: index),
            ]
        }
        var object: [String: Any] = [
            "id": turn.id.uuidString,
            "role": turn.role.rawValue,
            "created_at": turn.createdAt.map { ChatMetadataListing.formatDate($0) as Any } ?? NSNull(),
            "text": SyncHostPaths.syncedContent(turn.content, role: turn.role),
            "tool_calls": ChatToolDetailsFeature.objects(
                calls,
                in: 0 ..< (full ? maxFullToolCalls : calls.count),
                of: turn,
                full: full,
                mask: mask
            ),
            "images": images,
        ]
        if ChatToolDetailsFeature.isOn { object["tool_calls_total"] = calls.count }
        guard full else { return object }
        let thinking = mask.cut(SyncHostPaths.replyText(turn.thinking), to: maxFullTextBytes)
        object["thinking"] = thinking.text.isEmpty ? NSNull() as Any : thinking.text
        object["thinking_truncated"] = thinking.truncated
        let allDocuments = turn.attachments.filter { $0.isDocument && hasValidBlobHash($0) }
        object["truncated"] = calls.count > maxFullToolCalls || allDocuments.count > maxFullDocuments
        object["documents"] = allDocuments.prefix(maxFullDocuments).map { attachment -> [String: Any] in
            let text = cappedText(SyncHostPaths.relativeToDataFolder(attachment.loadDocumentContent() ?? ""))
            let name = attachment.filename.map { ($0 as NSString).lastPathComponent } ?? ""
            return [
                "filename": name.isEmpty ? NSNull() as Any : name,
                "size": documentSize(attachment) ?? text.text.utf8.count,
                "text": text.text,
                "truncated": text.truncated,
            ]
        }
        return object
    }

    /// A tool call's arguments as they leave the Mac.
    static func shownArguments(_ text: String, mask: ToolDetailMask) -> (text: String, truncated: Bool) {
        mask.cut(SyncHostPaths.relativeToDataFolder(text), to: maxFullTextBytes)
    }

    /// A tool's result as it leaves the Mac.
    static func shownResult(_ text: String, mask: ToolDetailMask) -> (text: String, truncated: Bool) {
        mask.cut(SyncHostPaths.toolResult(text), to: maxFullTextBytes)
    }

    /// False for a blob reference whose hash is not a content hash: a synced
    /// reference could otherwise name a file outside the blob folder.
    static func hasValidBlobHash(_ attachment: Attachment) -> Bool {
        switch attachment.kind {
        case .imageRef(let hash, _), .documentRef(_, let hash, _), .audioRef(let hash, _, _, _),
            .videoRef(let hash, _, _):
            return AttachmentBlobStore.isValidHash(hash)
        default: return true
        }
    }

    /// The UTF-8 size of `object` as JSON, to keep a page within its budget.
    private static func serializedSize(_ object: [String: Any]) -> Int {
        (try? JSONSerialization.data(withJSONObject: object).count) ?? 0
    }

    /// The attached file's size in bytes, as the chat's document chip shows it.
    private static func documentSize(_ attachment: Attachment) -> Int? {
        switch attachment.kind {
        case .document(_, _, let size), .documentRef(_, _, let size): return size
        default: return nil
        }
    }

    /// `text` cut to `limit` UTF-8 bytes on a character boundary, and whether
    /// it was cut.
    static func cappedText(_ text: String, to limit: Int = maxFullTextBytes) -> (text: String, truncated: Bool) {
        guard text.utf8.count > limit else { return (text, false) }
        var end = text.utf8.index(text.utf8.startIndex, offsetBy: limit)
        while end > text.startIndex, end.samePosition(in: text) == nil {
            end = text.utf8.index(before: end)
        }
        return (String(text[..<end]), true)
    }

    static func imagePath(chatId: UUID, turnId: UUID, index: Int) -> String {
        "/chats/\(chatId.uuidString)/turns/\(turnId.uuidString)/images/\(index)"
    }

    // MARK: - Bodies

    struct Patch: Equatable {
        var title: String?
        var archived: Bool?
        var pinned: Bool?
    }

    /// `{"title"?: String, "archived"?: Bool, "pinned"?: Bool}`, at least one.
    /// The title's control characters and line breaks become spaces, then it
    /// is trimmed and cut to `maxTitleLength` characters.
    static func parsePatch(_ body: Data) -> Result<Patch, Reply> {
        let expected = "Expected a JSON object with any of title (string), archived (bool), pinned (bool)."
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return .failure(.badRequest(expected))
        }
        var patch = Patch()
        if let raw = object["title"] {
            guard let title = raw as? String else { return .failure(.badRequest("title must be a string.")) }
            let breaks = CharacterSet.controlCharacters.union(.newlines)
            let flat = String(String.UnicodeScalarView(title.unicodeScalars.map { breaks.contains($0) ? " " : $0 }))
            let trimmed = flat.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .failure(.badRequest("title must not be empty.")) }
            patch.title = String(trimmed.prefix(maxTitleLength))
        }
        for key in ["archived", "pinned"] {
            guard let raw = object[key] else { continue }
            // JSONSerialization reads `1` and `true` alike; only a real JSON bool counts.
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return .failure(.badRequest("\(key) must be true or false."))
            }
            if key == "archived" { patch.archived = number.boolValue } else { patch.pinned = number.boolValue }
        }
        guard patch != Patch() else { return .failure(.badRequest(expected)) }
        return .success(patch)
    }

    /// `{"from_turn_id": "<turn id>"}`.
    static func parseTruncate(_ body: Data) -> Result<UUID, Reply> {
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
            let raw = object["from_turn_id"] as? String,
            let turnId = UUID(uuidString: raw.trimmingCharacters(in: .whitespaces))
        else { return .failure(.badRequest("Expected {\"from_turn_id\": \"<turn id>\"}.")) }
        return .success(turnId)
    }

    // MARK: - Handling

    /// Built off the main thread, then handed over whole.
    private struct Detail: @unchecked Sendable { let result: Result<[String: Any], Reply> }

    /// Does the work for an authenticated owner's request.
    @MainActor
    static func respond(
        to route: Route,
        query: [String: String],
        body: Data,
        external: Bool = false,
        key: ChatMessageKey? = nil
    ) async -> Reply {
        switch route {
        case .detail(let id):
            let page: Page
            switch parsePage(query) {
            case .success(let parsed): page = parsed
            case .failure(let reply): return reply
            }
            guard await listedChat(id) != nil, let session = await ChatSessionStore.loadAsync(id: id) else {
                return chatNotFound
            }
            var mask = ToolDetailMask.none
            if page.full {
                guard let loaded = await ToolDetailMask.load(agentId: session.agentId ?? Agent.defaultId) else {
                    return ChatMessagesAPI.Refusal.secretsUnreadable.reply
                }
                mask = loaded
            }
            let traced = await tracedCalls(in: session, page: page, mask: mask)
            // Only the all-agents key reaches these routes, which may read content.
            let agents = ChatMetadataListing.Agents.current(readsContent: true)
            let replies = ChatReplies.Listing.shown()
            let extras = ChatRowExtras.current()
            // Masking a long text takes time the main thread doesn't have.
            let detail = await Task.detached(priority: .userInitiated) { [mask] in
                Detail(
                    result: detailObject(
                        session: session,
                        page: page,
                        agents: agents,
                        replies: replies,
                        extras: extras,
                        traced: traced,
                        mask: mask
                    )
                )
            }.value
            switch detail.result {
            case .success(let object):
                let extras = await ParityFeatures.detailFields(for: session)
                return .json(object.merging(extras) { own, _ in own })
            case .failure(let reply): return reply
            }

        case .image(let chatId, let turnId, let index):
            guard await listedChat(chatId) != nil, let session = await ChatSessionStore.loadAsync(id: chatId) else {
                return chatNotFound
            }
            guard let turn = session.turns.first(where: { $0.id == turnId && isListed($0) }) else {
                return turnNotFound
            }
            let images = SessionTurnImages.entries(for: turn)
            guard images.indices.contains(index), let data = images[index].load() else {
                return .notFound("No image \(index) on that turn.")
            }
            return Reply(status: .ok, contentType: SessionTurnImages.mimeType(forData: data), body: data)

        case .update(let id):
            let patch: Patch
            switch parsePatch(body) {
            case .success(let parsed): patch = parsed
            case .failure(let reply): return reply
            }
            guard let current = await listedChat(id) else { return chatNotFound }
            return .json(row(for: apply(patch, to: current)))

        case .delete(let id):
            guard await listedChat(id) != nil else { return chatNotFound }
            // No suspension from here on: nothing can start a reply between
            // the check and the delete. Delete would stop a reply.
            if isReplying(id) { return chatIsReplying }
            ChatWindowManager.shared.deleteSession(id: id)
            return .noContent

        case .truncate(let id):
            let turnId: UUID
            switch parseTruncate(body) {
            case .success(let parsed): turnId = parsed
            case .failure(let reply): return reply
            }
            return await truncate(id, fromTurnId: turnId)

        case .context(let id):
            guard let session = await listedChat(id) else { return chatNotFound }
            let agentId = session.agentId ?? Agent.defaultId
            let usage = await PhoneContextUsage.compute(sessionId: id, agentId: agentId, model: session.selectedModel)
            let record = SyncContextUsage.Record(
                usage: usage,
                agentId: agentId.uuidString.lowercased(),
                model: session.selectedModel,
                updatedMs: SyncHostedRunContract.nowMs()
            )
            guard let data = try? JSONEncoder.osaurusCanonical().encode(record) else {
                return .error(.internalServerError, type: "server_error", "Could not encode the context usage.")
            }
            return Reply(status: .ok, contentType: Reply.jsonType, body: data)

        case .messages(let id): return await ChatMessagesAPI.list(id)
        case .deleteMessage(let id, let client): return await ChatMessagesAPI.delete(client, in: id)
        case .stop(let id): return await ChatMessagesAPI.stop(id, body: body)
        case .feature(let route, let ids):
            let request = ParityRequest(ids: ids, query: query, body: body, external: external)
            // Detached: what the phone asked for is done even when it hangs up.
            return await Task.detached(priority: .userInitiated) {
                await ParityFeatures.answer(request, by: route, key: key)
            }.value
        // `HTTPHandler` numbers the one and streams the other.
        case .postMessage, .events: return .notFound("Unknown chats route.")
        }
    }

    private static var chatNotFound: Reply { .notFound("No chat with that id.") }
    private static var turnNotFound: Reply { .notFound("No turn with that id in this chat.") }
    private static var chatIsReplying: Reply {
        .error(.conflict, type: "conflict_error", "The chat is replying. Try again when it finishes.")
    }

    private static var turnsNotDeleted: Reply {
        .error(.internalServerError, type: "server_error", "Not every turn could be deleted. Try again.")
    }

    @MainActor
    static func row(for session: ChatSessionData) -> [String: Any] {
        ChatMetadataListing.row(
            for: session,
            agents: .current(readsContent: true),
            replies: ChatReplies.Listing.shown(),
            extras: .current()
        )
    }

    /// The chat's metadata (no turns), when it is one `GET /chats` lists:
    /// the routes here never reach a chat the list leaves out (raw
    /// inference records, the app's internal conversations).
    @MainActor
    static func listedChat(_ id: UUID) async -> ChatSessionData? {
        await ChatSessionStore.loadAllAsync().first { $0.id == id }
    }

    /// Every live copy of the chat: open windows and tabs, and a shared
    /// registry instance.
    @MainActor
    static func liveSessions(_ id: UUID) -> [ChatSession] {
        let windows = ChatWindowManager.shared
        var seen = Set<ObjectIdentifier>()
        return
            ([windows.session(forSessionId: id), LiveChatSessionRegistry.shared.registeredSession(for: id)]
            .compactMap { $0 } + windows.sessions(forSessionId: id))
            .filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// Whether the chat is producing a reply right now, in a window or as a
    /// background task.
    @MainActor
    private static func isReplying(_ id: UUID) -> Bool {
        BackgroundTaskManager.sharedIfInitialized?.liveTask(forSessionId: id) != nil
            || liveSessions(id).contains(where: \.isStreaming)
    }

    /// Applies a patch through the sidebar's own calls, which also update
    /// every live copy, then refreshes every window's sidebar.
    @MainActor
    private static func apply(_ patch: Patch, to current: ChatSessionData) -> ChatSessionData {
        let manager = ChatSessionsManager.shared
        let id = current.id
        if let title = patch.title { manager.rename(id: id, title: title) }
        if let archived = patch.archived { manager.setArchived(id: id, archived: archived) }
        if let pinned = patch.pinned { manager.setPinned(id: id, pinned: pinned) }
        ChatWindowManager.shared.syncOpenSessions(id: id) { session in
            if let title = patch.title { session.title = title }
            if let archived = patch.archived { session.archived = archived }
            if let pinned = patch.pinned { session.pinned = pinned }
        }
        if let listed = manager.session(for: id) { return listed }
        var updated = current
        if let title = patch.title { updated.title = title }
        if let archived = patch.archived { updated.archived = archived }
        if let pinned = patch.pinned { updated.pinned = pinned }
        return updated
    }

    /// Drops `turnId` and every turn after it. An open chat is cut through
    /// its own `deleteTurn` (the Mac's turn delete, which saves), so its next
    /// save cannot put the turns back; otherwise the stored chat is cut.
    /// Refused with `409` while the chat is replying, or when it changed
    /// while the transcript was being read. `removed` counts listed turns.
    /// Cut from its first turn, the chat stays, without turns.
    @MainActor
    private static func truncate(_ id: UUID, fromTurnId turnId: UUID) async -> Reply {
        guard await listedChat(id) != nil, let stored = await ChatSessionStore.loadAsync(id: id) else {
            return chatNotFound
        }
        // No suspension from here on: a reply cannot start, nor a save land,
        // between these checks and the cut.
        if isReplying(id) { return chatIsReplying }
        let live = liveSessions(id)
        let removed: Int
        let updated: ChatSessionData
        if let first = live.first {
            guard let index = first.turns.firstIndex(where: { $0.id == turnId }) else { return turnNotFound }
            removed = first.turns[index...].filter { $0.role != .tool && $0.role != .system }.count
            for session in live where session.deleteTurn(id: turnId) == .failed { return turnsNotDeleted }
            updated = ChatSessionsManager.shared.session(for: id) ?? stored
        } else {
            // A save that landed while the store was read (a reply that just
            // finished) is newer than this copy: cutting it would drop turns.
            if let listed = ChatSessionsManager.shared.session(for: id), listed.updatedAt > stored.updatedAt {
                return .error(.conflict, type: "conflict_error", "The chat changed while it was read. Try again.")
            }
            var session = stored
            guard let index = session.turns.firstIndex(where: { $0.id == turnId }) else { return turnNotFound }
            let cut = session.turns[index...]
            removed = cut.filter(isListed).count
            session.turns.removeSubrange(index...)
            session.updatedAt = Date()
            let left: Int
            do {
                left = try ChatSessionStore.removeTurns(
                    Set(cut.map(\.id)),
                    from: id,
                    shown: Set(session.turns.map(\.id))
                )
            } catch {
                return turnsNotDeleted
            }
            // Turns added meanwhile stay. With none kept here the chat is as they left it.
            if left == 0 || !session.turns.isEmpty { ChatSessionsManager.shared.saveAsync(session) }
            NotificationCenter.default.post(name: ChatHistoryWriter.didPersistExternallyNotification, object: nil)
            updated = session
        }
        return .json(["chat": row(for: updated), "removed": removed])
    }
}
