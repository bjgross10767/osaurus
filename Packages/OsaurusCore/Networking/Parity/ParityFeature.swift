//
//  ParityFeature.swift
//  osaurus
//
//  Where the features of the phone API (what the owner's phone can do that
//  the Mac's chat window can) meet the shared chat routes, chat rows and
//  event stream. A feature is one file in this folder with its
//  `ParityFeature`, one line in `ParityFeatures.all`, and, once complete, its
//  flag in `HTTPHandler.connectFeatures`.
//
//  Every route here passes the gate of `/chats/{id}`
//  (`HTTPHandler.handleChatEndpoint`): the owner's all-agents key on this Mac
//  or through the Secure Channel, never from a browser.
//

import Foundation
import NIOHTTP1

struct ParityFeature: Sendable {
    var routes: [ParityRoute] = []
    /// Called once per answer; what it returns adds fields to each chat row.
    var rowFields: (@MainActor @Sendable () -> ChatRowExtras.Fields)?
    var events: ChatEventSource?
}

enum ParityFeatures {
    static let all: [ParityFeature] = []

    /// The first path segments the routes use: owner only, and for a remote
    /// caller only through the Secure Channel, whatever comes after them.
    static let roots = Set(all.flatMap(\.routes).compactMap { $0.segments.first })

    /// The route for a normalized path. Nil when no feature has the path, so
    /// it is answered as if there were no features.
    static func route(
        method: HTTPMethod,
        path: String,
        in features: [ParityFeature] = all
    ) -> Result<ChatsAPI.Route, ChatsAPI.Reply>? {
        let known = features.flatMap(\.routes).compactMap { route in route.ids(in: path).map { (route, $0) } }
        guard !known.isEmpty else { return nil }
        guard let (route, ids) = known.first(where: { $0.0.method == method }) else {
            let refusal = ChatMessagesAPI.Refusal(
                status: .methodNotAllowed,
                code: "method_not_allowed",
                message: "\(path) does not accept this method."
            )
            return .failure(refusal.reply)
        }
        return .success(.feature(route, ids: ids))
    }

    static func hasPath(_ path: String) -> Bool {
        all.contains { $0.routes.contains { $0.ids(in: path) != nil } }
    }
}

// MARK: - Routes

struct ParityRequest: Sendable {
    /// What stands in the path's `{}` places, the chat's id left out.
    var ids: [String] = []
    var query: [String: String] = [:]
    var body = Data()
    /// The caller is not on this Mac.
    var external = false
}

struct ParityRoute: Equatable, Sendable {
    typealias Handler = @Sendable (ParityRequest) async -> ChatsAPI.Reply

    let method: HTTPMethod
    /// Without `/v1` or `/api`; a segment in braces stands for any text:
    /// `/chats/{chat}/project`.
    let path: String
    /// Runs to its end even when the phone hangs up.
    let handle: Handler

    init(_ method: HTTPMethod, _ path: String, handle: @escaping Handler) {
        (self.method, self.path, self.handle) = (method, path, handle)
    }

    /// `/chats/{chat}/<rest>`, for a chat of the owner's; else the
    /// `invalid_request` or `chat_not_found` every such route shares.
    static func chat(
        _ method: HTTPMethod,
        _ rest: String,
        handle: @escaping @Sendable (ChatSessionData, ParityRequest) async -> ChatsAPI.Reply
    ) -> ParityRoute {
        ParityRoute(method, "/chats/{chat}/\(rest)") { request in
            guard let id = request.ids.first.flatMap(UUID.init(uuidString:)) else {
                return ChatMessagesAPI.Refusal.invalid("The chat id must be a UUID.").reply
            }
            guard let chat = await ChatMessagesAPI.chat(id) else { return ChatMessagesAPI.Refusal.chatNotFound.reply }
            var request = request
            request.ids.removeFirst()
            return await handle(chat, request)
        }
    }

    static func == (lhs: ParityRoute, rhs: ParityRoute) -> Bool { lhs.method == rhs.method && lhs.path == rhs.path }

    var segments: [String] { path.dropFirst().components(separatedBy: "/") }

    /// The texts in the `{}` places when `path` is one of this route's.
    func ids(in path: String) -> [String]? {
        let (pattern, given) = (segments, path.dropFirst().components(separatedBy: "/"))
        guard pattern.count == given.count else { return nil }
        var ids: [String] = []
        for (expected, segment) in zip(pattern, given) {
            if expected.hasPrefix("{"), !segment.isEmpty {
                ids.append(segment)
            } else if expected != segment {
                return nil
            }
        }
        return ids
    }
}

// MARK: - Chat rows

/// The fields features add to every chat row.
struct ChatRowExtras: Sendable {
    typealias Fields = @Sendable (ChatSessionData) -> [String: Any]

    var all: [Fields] = []

    @MainActor
    static func current() -> ChatRowExtras {
        ChatRowExtras(all: ParityFeatures.all.compactMap { $0.rowFields?() })
    }

    func fields(for chat: ChatSessionData) -> [String: Any] {
        all.reduce(into: [:]) { row, fields in row.merge(fields(chat)) { first, _ in first } }
    }
}

// MARK: - Events

/// What a feature shows in a chat's event stream, replying or not.
/// `ChatEventWatcher` asks for `state` on the main thread, up to ten times a
/// second for a followed chat, so it only looks at what is in memory. To be
/// asked at once, call `ChatEventWatcher.shared.sample(chat)`.
struct ChatEventSource: Sendable {
    /// JSON fields of the `state` event.
    typealias Fields = [String: Any]

    struct Event {
        var name: String
        var data: [String: Any]
    }

    /// Text that can hold a secret is masked with `secrets` here
    /// (`SecretScrubber`): it goes out as returned.
    var state: @MainActor @Sendable (_ chat: ChatSessionData, _ secrets: [String: String]) -> Fields
    /// The events to send when `state` changed.
    var events: @MainActor @Sendable (_ chat: UUID, _ old: Fields, _ new: Fields) -> [Event]
}
