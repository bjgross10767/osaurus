//
//  ParityFeature.swift
//  osaurus
//
//  Where the features of the phone API (what the owner's phone can do that
//  the Mac's chat window can) meet the shared chat routes, chat rows and
//  event stream. A feature is one file in this folder with its
//  `ParityFeature`, and one line in `ParityFeatures.table`, added when it is
//  complete: that line turns on its routes, fields, events and flag.
//
//  Every route here passes the gate of `/chats/{id}`
//  (`HTTPHandler.handleChatEndpoint`): the owner's all-agents key on this Mac
//  or through the Secure Channel, never from a browser. The key must also be
//  on this Mac's own list (`ParityFeatures.answer`).
//

import Foundation
import NIOHTTP1
import os

struct ParityFeature: Sendable {
    /// Its name in `features` of `GET /agents/{id}`.
    let flag: String
    /// It can't work without `chat_messages`. While that isn't released its
    /// routes answer as unknown ones do and nothing else of it shows.
    /// No default: whoever adds a feature has to say it.
    let needsMessageQueue: Bool
    var routes: [ParityRoute] = []
    /// Called once per answer; what it returns adds fields to each chat row.
    var rowFields: (@MainActor @Sendable () -> ChatRowExtras.Fields)?
    /// Fields beside `chat` in `GET /chats/{id}`, given the stored chat with
    /// its turns. Secrets are masked here: they go out as returned.
    var detailFields: (@MainActor @Sendable (ChatSessionData) async -> [String: Any])?
    var events: ChatEventSource?

    var isAvailable: Bool { !needsMessageQueue || ChatMessagesAPI.isAvailable }
}

enum ParityFeatures {
    private static let table: [ParityFeature] = [
        ChatProjectsFeature.feature,
        ChatTodoFeature.feature,
        ChatExportFeature.feature,
        ChatToolDetailsFeature.feature,
    ]

    /// Every feature there is, available or not.
    static var all: [ParityFeature] {
        #if DEBUG
            if let forced = tableForTesting.withLock({ $0 }) { return forced }
        #endif
        return table
    }

    #if DEBUG
        static let tableForTesting = OSAllocatedUnfairLock<[ParityFeature]?>(initialState: nil)
    #endif

    /// The only first path segments a route may begin with. They become owner
    /// only as a whole, and the branches `HTTPHandler` has for other paths
    /// win over the table, so a new one is a decision, not a side effect.
    static let allowedRoots: Set<String> = ["chats", "projects", "folders"]

    /// The one switch of all features. While it is false their routes answer
    /// as unknown ones do and nothing else of them shows. Debug builds have
    /// them anyway, so that their tests run.
    static let areReleased = false

    static var available: [ParityFeature] {
        #if DEBUG
            available(released: true)
        #else
            available(released: areReleased)
        #endif
    }

    static func available(released: Bool) -> [ParityFeature] { released ? all.filter(\.isAvailable) : [] }

    /// The first path segments the routes use: owner only, and for a remote
    /// caller only through the Secure Channel, whatever comes after them.
    /// Those of unavailable features too.
    static var roots: Set<String> { Set(all.flatMap(\.routes).compactMap { $0.segments.first }) }

    /// The route for a normalized path. Nil when no available feature has the
    /// path, so it is answered as if there were no features.
    static func route(method: HTTPMethod, path: String) -> Result<ChatsAPI.Route, ChatsAPI.Reply>? {
        let known = available.flatMap(\.routes).compactMap { route in route.ids(in: path).map { (route, $0) } }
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
        available.contains { $0.routes.contains { $0.ids(in: path) != nil } }
    }

    /// Does what an authenticated owner asks. The gate goes by the key's
    /// signature, which one made on another Mac of the owner's has too, and
    /// one the list alone knows was revoked; as with a message, neither gets
    /// further. A message may wait until the list can be read; this can't.
    static func answer(_ request: ParityRequest, by route: ParityRoute, key: ChatMessageKey?) async -> ChatsAPI.Reply {
        var state = key?.state
        if state == .unknown {
            // Not read yet, or not when it was last tried.
            APIKeyManager.shared.reload()
            state = key?.state
        }
        switch state {
        case .active:
            var request = request
            request.keyNonce = key?.nonce ?? ""
            return await route.handle(request)
        case .unknown: return ChatMessagesAPI.Refusal.keyListUnreadable.reply
        case .revoked, .expired, nil: return ChatMessagesAPI.Refusal.keyNotAccepted.reply
        }
    }

    @MainActor
    static func detailFields(for chat: ChatSessionData) async -> [String: Any] {
        var all: [String: Any] = [:]
        for feature in available {
            guard let fields = await feature.detailFields?(chat) else { continue }
            all.merge(fields) { first, _ in first }
        }
        return all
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
    /// Names the caller's key, for `ResendAnswers`.
    var keyNonce = ""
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
    /// `invalid_request` or `chat_not_found` every such route shares. One
    /// that changes something is refused when another of the owner's Macs
    /// answers the chat.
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
            if method != .GET {
                let elsewhere = await DispatchSessionContinuation.hostDeviceElsewhere(chat.hostDevice)
                if elsewhere != nil { return ChatMessagesAPI.Refusal.hostedElsewhere.reply }
            }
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
        ChatRowExtras(all: ParityFeatures.available.compactMap { $0.rowFields?() })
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

    /// Reads and masks what `state` can't: awaited before a chat is first
    /// shown, and when its secrets were read again.
    var prepare: (@MainActor @Sendable (_ chat: ChatSessionData, _ secrets: ToolSecrets) async -> Void)?
    /// Text that can hold a secret is masked here (`ToolDetailMask`), or left
    /// out while a secret can't be read: it goes out as returned.
    var state: @MainActor @Sendable (_ chat: ChatSessionData, _ secrets: ToolSecrets) -> Fields
    /// The events to send when `state` changed.
    var events: @MainActor @Sendable (_ chat: UUID, _ old: Fields, _ new: Fields) -> [Event]
}
