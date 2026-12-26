//
//  ChatDraftStore.swift
//  osaurus
//
//  Store for unsent composer drafts (text plus pending attachments), keyed
//  by the chat they belong to. Text drafts also survive quit and relaunch. A draft typed into a
//  saved chat is keyed by that chat's session id; a draft typed into a
//  not-yet-sent "New Chat" is keyed by the agent it was typed under, so
//  switching agents and back brings it up again, like switching tabs.
//

import Foundation
import SwiftUI
import os

/// `ChatSession.composerGeneration` as seen by the composer. Delivered via
/// the environment (not an init argument) because `FloatingInputCard`'s
/// call site in `ChatView` is already at the type-checker's limit.
private struct ComposerGenerationKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    var composerGeneration: Int {
        get { self[ComposerGenerationKey.self] }
        set { self[ComposerGenerationKey.self] = newValue }
    }
}

@MainActor
final class ChatDraftStore {
    static let shared = ChatDraftStore()

    enum Key: Hashable {
        case session(UUID)
        case newChat(agentId: UUID?)
    }

    /// Everything the composer was holding when the user navigated away.
    struct Draft: Equatable {
        var text: String
        var attachments: [Attachment]

        init(text: String, attachments: [Attachment] = []) {
            self.text = text
            self.attachments = attachments
        }

        /// True when there is nothing worth bringing back: no attachments
        /// and no text beyond whitespace.
        var isEmpty: Bool {
            attachments.isEmpty
                && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private var drafts: [Key: Draft] = [:]

    /// A chat's queued messages. `session` is nil once nothing will send
    /// them: their chat was closed, or the app quit.
    private struct Queue {
        weak var session: ChatSession?
        let key: Key
        var draft: Draft
        /// The messages were put in `session`'s composer after its chat was
        /// opened again. They stay here until they are sent or cleared.
        var isRestored = false
    }
    private struct SavedQueue: Codable {
        let key: String
        let text: String
        let attachments: [Attachment]
    }
    private var queues: [Queue] = []

    init() {}

    /// Remember `draft` for `key`. An empty draft (whitespace-only text and
    /// no attachments) is not stored so a draft the user deleted does not
    /// come back later.
    func stash(_ draft: Draft, for key: Key) {
        guard !draft.isEmpty else { return }
        drafts[key] = draft
    }

    /// Text-only convenience for callers and tests that have no attachments.
    func stash(_ text: String, for key: Key) {
        stash(Draft(text: text), for: key)
    }

    /// Return and forget the draft stored for `key`, if any.
    func take(for key: Key) -> Draft? {
        drafts.removeValue(forKey: key)
    }

    /// The files of every draft and queued message kept here.
    var heldAttachments: [Attachment] { drafts.values.flatMap(\.attachments) + queues.flatMap(\.draft.attachments) }

    func removeAll() {
        drafts.removeAll()
        queues.removeAll()
    }

    // MARK: - Queued messages

    static func queueURL() -> URL { OsaurusPaths.chatHistory().appendingPathComponent("chat-queued.json") }

    /// Keeps `session`'s queued messages, on disk at once, until they are
    /// sent or cancelled.
    func noteQueue(of session: ChatSession) {
        let index = queues.firstIndex { $0.session === session && !$0.isRestored }
        let sends = [session.unsavedQueuedSend].compactMap { $0 } + session.queuedSends
        guard index != nil || !sends.isEmpty else { return }
        if let index { queues.remove(at: index) }
        if !sends.isEmpty {
            let draft = Draft(
                text: sends.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n"),
                attachments: sends.flatMap(\.attachments)
            )
            queues.append(Queue(session: session, key: session.draftKey, draft: draft))
        }
        saveQueues()
    }

    /// `session` will not send its queued messages: they wait for the chat
    /// to be opened again.
    func releaseQueue(of session: ChatSession) {
        returnRestored(from: session)
        for index in queues.indices where queues[index].session === session { queues[index].session = nil }
    }

    /// The messages nothing will send any more, for `session`'s composer.
    func restoreQueue(for key: Key, in session: ChatSession) -> Draft? {
        let left = queues.filter { $0.key == key && $0.session == nil }.map(\.draft)
        guard !left.isEmpty else { return nil }
        queues.removeAll { $0.key == key && $0.session == nil }
        let draft = Draft(text: left.map(\.text).joined(separator: "\n\n"), attachments: left.flatMap(\.attachments))
        queues.append(Queue(session: session, key: key, draft: draft, isRestored: true))
        return draft
    }

    /// Saves `session`'s composer as it is now, when it has restored messages.
    @discardableResult
    func noteRestored(in session: ChatSession) -> Bool {
        guard let index = queues.firstIndex(where: { $0.session === session && $0.isRestored }) else { return false }
        let draft = Draft(text: session.unsentComposerText, attachments: session.pendingAttachments)
        guard !draft.isEmpty else {
            forgetRestored(in: session)
            return false
        }
        queues[index].draft = draft
        saveQueues()
        return true
    }

    /// The restored messages were sent, queued again or cleared.
    func forgetRestored(in session: ChatSession) {
        guard queues.contains(where: { $0.session === session && $0.isRestored }) else { return }
        queues.removeAll { $0.session === session && $0.isRestored }
        saveQueues()
    }

    /// `session` leaves its chat with restored messages still unsent.
    @discardableResult
    func returnRestored(from session: ChatSession) -> Bool {
        guard noteRestored(in: session),
            let index = queues.firstIndex(where: { $0.session === session && $0.isRestored })
        else { return false }
        queues[index].session = nil
        queues[index].isRestored = false
        return true
    }

    /// The chat was deleted.
    func discardQueue(for key: Key) {
        guard queues.contains(where: { $0.key == key }) else { return }
        queues.removeAll { $0.key == key }
        saveQueues()
    }

    private func saveQueues() {
        let url = Self.queueURL()
        guard !queues.isEmpty else { return EncryptedFileStore.removeTwins(forPlaintextURL: url) }
        do {
            let saved = queues.map {
                SavedQueue(key: $0.key.persistedName, text: $0.draft.text, attachments: $0.draft.attachments)
            }
            OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
            try EncryptedFileStore.writePolicyAware(JSONEncoder().encode(saved), toPlaintextURL: url)
        } catch {
            Logger(subsystem: "ai.osaurus", category: "chat.queue")
                .error("queued messages were not saved: \(String(describing: error), privacy: .public)")
        }
    }

    /// Reads what was still queued when the app last ended. It stays on disk
    /// until its chat is opened.
    func restoreQueues() {
        let url = Self.queueURL()
        guard EncryptedFileStore.existingTwin(forPlaintextURL: url) != nil else { return }
        guard let data = try? EncryptedFileStore.readPolicyAware(plaintextURL: url),
            let saved = try? JSONDecoder().decode([SavedQueue].self, from: data)
        else { return HostContinuationInbox.Store.setAside(url) }
        queues += saved.compactMap { item in
            Key(persistedName: item.key).map {
                Queue(session: nil, key: $0, draft: Draft(text: item.text, attachments: item.attachments))
            }
        }
    }

    // MARK: - Quit / relaunch

    /// Text drafts written at quit and read back once at launch. Attachments
    /// are not persisted: their bytes may live only in the composer.
    static func persistenceURL() -> URL {
        OsaurusPaths.config().appendingPathComponent("chat-drafts.json")
    }

    /// Stash every open composer's text (without clearing it) and write all
    /// text drafts. Called from `applicationWillTerminate`.
    func persistForQuit(openSessions: [ChatSession], to url: URL = ChatDraftStore.persistenceURL()) {
        for session in openSessions {
            if noteRestored(in: session) { continue }
            let text = session.unsentComposerText
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let existing = drafts[session.draftKey]?.attachments ?? []
            drafts[session.draftKey] = Draft(text: text, attachments: existing)
        }
        var encoded: [String: String] = [:]
        for (key, draft) in drafts {
            let text = draft.text
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            encoded[key.persistedName] = text
        }
        if encoded.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard let data = try? JSONEncoder().encode(encoded) else { return }
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        try? data.write(to: url, options: .atomic)
    }

    /// Read the drafts written at the last quit, then delete the file so a
    /// draft that is sent and followed by a crash does not come back.
    /// Drafts already stashed in this run win.
    func restorePersisted(from url: URL = ChatDraftStore.persistenceURL()) {
        guard let data = try? Data(contentsOf: url) else { return }
        try? FileManager.default.removeItem(at: url)
        guard let decoded = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        for (name, text) in decoded {
            guard let key = Key(persistedName: name), drafts[key] == nil else { continue }
            stash(Draft(text: text), for: key)
        }
    }
}

extension ChatDraftStore.Key {
    var persistedName: String {
        switch self {
        case .session(let id): return "session:\(id.uuidString)"
        case .newChat(let agentId): return "agent:\(agentId?.uuidString ?? "default")"
        }
    }

    init?(persistedName: String) {
        let parts = persistedName.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        switch parts[0] {
        case "session":
            guard let id = UUID(uuidString: parts[1]) else { return nil }
            self = .session(id)
        case "agent":
            if parts[1] == "default" {
                self = .newChat(agentId: nil)
            } else {
                guard let id = UUID(uuidString: parts[1]) else { return nil }
                self = .newChat(agentId: id)
            }
        default:
            return nil
        }
    }
}
