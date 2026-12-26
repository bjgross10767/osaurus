// Copyright © 2026 osaurus.

import Combine
import Foundation
import Security
import Testing

@testable import OsaurusCore

/// Replies a test writes by hand: each waits until the test ends it.
final class HandWrittenReplies: ChatEngineProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var open: [AsyncThrowingStream<String, Error>.Continuation] = []
    private var isAutomatic = false
    private var hasSpoken = false
    private var started = 0
    private var request: String?
    /// All that the last reply was asked with.
    var lastRequest: String? { lock.withLock { request } }

    var count: Int { lock.withLock { started } }

    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        lock.withLock { self.request = "\(request.messages)" }
        return AsyncThrowingStream { continuation in
            let automatic = lock.withLock {
                started += 1
                if !isAutomatic { open.append(continuation) }
                return isAutomatic
            }
            if automatic {
                continuation.yield("ok")
                continuation.finish()
            }
        }
    }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "HandWrittenReplies", code: 1)
    }

    func say(_ text: String) {
        let open = lock.withLock {
            hasSpoken = true
            return self.open
        }
        for stream in open { stream.yield(text) }
    }

    /// A reply that ends well has said something: an empty one counts as failed.
    func end(_ error: (any Error)? = nil) {
        let (ended, silent) = lock.withLock {
            defer { (open, hasSpoken) = ([], false) }
            return (open, !hasSpoken)
        }
        for stream in ended {
            if error == nil, silent { stream.yield("ok") }
            stream.finish(throwing: error)
        }
    }

    /// Replies wait for the test again, after `endAll`.
    func hold() { lock.withLock { isAutomatic = false } }

    /// Ends what runs, and from now on every reply at once.
    func endAll() {
        lock.withLock { isAutomatic = true }
        end()
    }
}

/// A chat with its own storage, the phone's side of the API, and the queue.
@MainActor
final class PhoneChat {
    let id = UUID()
    let replies = HandWrittenReplies()
    let session: ChatSession

    /// `answers`: the agent answers by itself, instead of `replies`.
    init(agent: UUID? = nil, answers: Bool = false) {
        session = ChatSession()
        if let agent { session.agentId = agent }
        if !answers {
            session.forceChatEngineRouteForTests = true
            session.chatEngineFactory = { [replies] _ in replies }
        }
        session.sessionId = id
        session.turns = [ChatTurn(role: .user, content: "hello"), ChatTurn(role: .assistant, content: "hi")]
        session.isDirty = true
        session.save()
        LiveChatSessionRegistry.shared.register(session, id: id)
    }

    /// Runs `body` with empty storage and queues.
    static func run(_ body: @MainActor @Sendable @escaping () async throws -> Void) async throws {
        try await ChatHistoryTestStorage.run {
            ChatMessagesAPI.availabilityForTesting.withLock { $0 = true }
            defer { ChatMessagesAPI.availabilityForTesting.withLock { $0 = nil } }
            await ChatMessageQueue.shared._reloadForTesting(empty: true)
            ChatRelayService.shared._reloadForTesting(empty: true)
            let result: Result<Void, any Error>
            do { result = .success(try await body()) } catch { result = .failure(error) }
            ChatRelayStore.flushSync(timeout: 5)
            await ChatMessageQueue.shared._reloadForTesting(empty: true)
            ChatRelayService.shared._reloadForTesting(empty: true)
            LiveChatSessionRegistry.shared._resetForTesting()
            try result.get()
        }
    }

    struct Answer {
        let status: Int
        let body: Data
        var object: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
        var code: String? { (object["error"] as? [String: Any])?["code"] as? String }
        var messageId: String? { object["message_id"] as? String }

        init(_ reply: ChatsAPI.Reply) {
            status = Int(reply.status.code)
            body = reply.body
        }
    }

    @discardableResult
    func post(
        _ client: UUID = UUID(),
        _ text: String,
        _ more: [String: Any] = [:],
        key: ChatMessageKey? = nil
    ) async throws -> Answer {
        let fields: [String: Any] = ["client_message_id": client.uuidString, "text": text]
        let body = try JSONSerialization.data(withJSONObject: fields.merging(more) { _, new in new })
        let number = ChatMessageArrivals.shared.take(chat: id)
        return await Task.detached { [id] in
            Answer(await ChatMessagesAPI.post(body, to: id, number: number, external: false, key: key))
        }.value
    }

    func delete(_ client: UUID) async -> Answer { Answer(await ChatMessagesAPI.delete(client, in: id)) }

    func list() async -> Answer { Answer(await ChatMessagesAPI.list(id)) }

    /// `GET .../messages`, one row.
    func message(_ client: UUID) async -> [String: Any]? {
        let rows = Answer(await ChatMessagesAPI.list(id)).object["messages"] as? [[String: Any]]
        return rows?.first { $0["client_message_id"] as? String == client.uuidString }
    }

    func status(_ client: UUID) -> ChatMessageRecord.Status? {
        ChatMessageQueue.shared.currentMessages(in: id).first { $0.clientId == client }?.status
    }

    /// What the disk says of the message now.
    func saved(_ client: UUID) async -> ChatMessageRecord? {
        await ChatMessageStore.shared.load(only: [id]).chats[id]?.first { $0.clientId == client }
    }

    /// What the user turns say after the opening exchange.
    var sent: [String] { session.turns.filter { $0.role == .user }.dropFirst().map(\.content) }

    /// Starts a reply typed at the Mac and waits until it is written.
    func busy() async throws {
        replies.hold()
        let before = replies.count
        session.send("typed on the Mac")
        try await waitUntil { self.replies.count > before && self.session.isStreaming }
    }

    func idle() async throws {
        try await waitUntil { !self.session.isStreaming && !self.session.hasRunUnderWay }
    }

    /// Every message is over, and in the stored chat unless it never got there.
    func settled() async throws {
        try await waitUntil {
            let records = ChatMessageQueue.shared.currentMessages(in: self.id)
            return records.allSatisfy { !$0.isOpen }
        }
    }

    func relaunch(at date: Date? = nil) async {
        await ChatMessageQueue.shared._reloadForTesting()
        if let date { ChatMessageQueue.shared.now = { date } }
    }
}

@MainActor
func waitUntil(
    timeout: Duration = .seconds(10),
    _ what: Comment? = nil,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ predicate: @MainActor () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await predicate() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record(what ?? "timed out", sourceLocation: sourceLocation)
    throw CancellationError()
}

/// When a message's key is revoked, once the chat has taken the message.
enum KeyEnds: CaseIterable, Sendable {
    case asTheRunBegins, whileItPrepares

    @MainActor
    func revoke(_ key: ChatMessageKey, in session: ChatSession) -> AnyCancellable {
        let count = session.turns.count
        func revoke() { RevocationStore.shared.revokeKey(address: key.issuer, nonce: key.nonce) }
        switch self {
        case .asTheRunBegins:
            return session.$isStreaming.sink { if $0 { revoke() } }
        // The empty answer is added after the first check.
        case .whileItPrepares:
            return session.$turns.sink { if $0.count > count + 1, $0.last?.role == .assistant { revoke() } }
        }
    }
}

/// A Keychain in memory that can be locked or lose its items.
final class LockableKeychain: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var locked = false
    private var hidden = false
    private var lockedStatus = errSecInteractionNotAllowed
    var isLocked: Bool {
        get { lock.withLock { locked } }
        set { lock.withLock { locked = newValue } }
    }

    /// macOS refuses this app, for good.
    func deny() {
        lock.withLock { (locked, lockedStatus) = (true, errSecAuthFailed) }
    }

    /// Says that nothing is there, although it is.
    var isHidden: Bool {
        get { lock.withLock { hidden } }
        set { lock.withLock { hidden = newValue } }
    }

    /// Uses it for the queue's files while `body` runs, from an unread key on.
    @MainActor
    static func run(_ body: (LockableKeychain) async throws -> Void) async throws {
        let backend = LockableKeychain()
        Keychain._setBackendForTesting(backend)
        ChatMessageSeal._forgetKeyForTesting()
        defer {
            Keychain._setBackendForTesting(nil)
            ChatMessageSeal._forgetKeyForTesting()
        }
        try await body(backend)
    }

    private func name(_ query: [String: Any]) -> String {
        "\(query[kSecAttrService as String] ?? "")/\(query[kSecAttrAccount as String] ?? "")"
    }

    func all() -> [String: Data] { lock.withLock { items } }
    func replaceAll(_ new: [String: Data]) { lock.withLock { items = new } }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        lock.withLock {
            if locked { return (lockedStatus, nil) }
            guard !hidden, let data = items[name(query)] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data as AnyObject)
        }
    }
    func add(attributes: [String: Any]) -> OSStatus {
        lock.withLock {
            if locked { return lockedStatus }
            if items[name(attributes)] != nil { return errSecDuplicateItem }
            items[name(attributes)] = attributes[kSecValueData as String] as? Data
            return errSecSuccess
        }
    }
    func update(query: [String: Any], attributes: [String: Any]) -> OSStatus {
        lock.withLock {
            if locked { return lockedStatus }
            guard items[name(query)] != nil else { return errSecItemNotFound }
            items[name(query)] = attributes[kSecValueData as String] as? Data
            return errSecSuccess
        }
    }
    func delete(query: [String: Any]) -> OSStatus {
        lock.withLock { items.removeValue(forKey: name(query)) == nil ? errSecItemNotFound : errSecSuccess }
    }
}
