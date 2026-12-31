//
//  ChatStatusNotifier.swift
//  osaurus
//
//  macOS notifications for chats the user isn't looking at: one when a
//  chat fails (the red X) and one when it needs their input (the question
//  mark). Listens to `SessionActivityMonitor.events`; the decision is
//  `ChatStatusNotificationPolicy`. The title is the chat's title, the body
//  "Needs your input" or "Failed: <reason>", and clicking it opens the
//  chat. Authorization is asked the first time a notification is due.
//  Off with General → Notifications → Notify When a Chat Fails or Needs You.
//
//  A chat flagged "Notify Me About This Chat" (`ChatNotifyStore`) also
//  notifies when a reply finishes, gets the two above with the setting off,
//  and counts on the Dock icon while its reply is unread.
//

import AppKit
import Combine
import Foundation
import UserNotifications

@MainActor
final class ChatStatusNotifier {
    static let shared = ChatStatusNotifier()

    nonisolated static let userInfoKey = "chatStatusSessionId"

    /// Reads the setting. Injectable for tests.
    var isEnabled: () -> Bool = { NotificationPreferencesStore.snapshot().chatStatusDesktop }
    /// Whether the user is looking at the chat (frontmost, visible tab).
    var isViewing: (UUID) -> Bool = { ChatWindowManager.shared.isSessionFrontmost($0) }
    /// The chat's title for the notification.
    var chatTitle: (UUID) -> String = { id in
        let title = ChatSessionsManager.shared.session(for: id)?.title ?? ""
        return title.isEmpty ? L("New chat") : title
    }
    /// Asks for permission once, the first time a notification is due.
    var authorize: () async -> Bool = { await NotificationService.shared.requestAuthorizationIfNeeded() }
    /// The chats flagged to notify. Replaced in tests.
    var flags: ChatNotifyStore = .shared
    /// Whether the user is looking at the chat when its reply finishes.
    var isShowing: (UUID) -> Bool = { ChatWindowManager.shared.viewedChatSessionId() == $0 }
    /// A delegated subagent's chat.
    var isDelegated: (UUID) -> Bool = { ChatSessionsManager.shared.session(for: $0)?.source == .delegation }
    /// The chat's finished reply.
    var latestReply: (UUID) -> ChatReplyPreview.Reply? = { ChatStatusNotifier.storedReply($0) }
    /// The Dock icon's badge; nil clears it.
    var badge: (String?) -> Void = { NSApp?.dockTile.badgeLabel = $0 }
    /// Posts and removals; replaced in tests.
    var poster: (UNNotificationRequest) -> Void = { NotificationService.shared.add($0) }
    var remover: ([String]) -> Void = { NotificationService.shared.removeDelivered(identifiers: $0) }

    private(set) var policy = ChatStatusNotificationPolicy()
    private var monitor: SessionActivityMonitor?
    private var cancellables: Set<AnyCancellable> = []
    private var authorization: Task<Bool, Never>?
    private var unreadIds: Set<UUID> = []

    init() {}

    /// Starts listening. Called once at launch.
    func start(monitor: SessionActivityMonitor = .shared) {
        guard self.monitor == nil else { return }
        self.monitor = monitor
        monitor.events
            .sink { [weak self] event in
                MainActor.assumeIsolated { self?.handle(event) }
            }
            .store(in: &cancellables)
        monitor.turnEnds
            .sink { [weak self] end in
                MainActor.assumeIsolated { self?.turnEnded(end.sessionId, end.outcome) }
            }
            .store(in: &cancellables)
        monitor.viewed
            .sink { [weak self] sessionId in
                MainActor.assumeIsolated { self?.flags.markRead(sessionId) }
            }
            .store(in: &cancellables)
        flags.$chats
            .sink { [weak self] chats in
                MainActor.assumeIsolated { self?.unreadChanged(Set(chats.filter(\.value.unread).keys)) }
            }
            .store(in: &cancellables)
        monitor.$indicators
            .sink { [weak self] indicators in
                MainActor.assumeIsolated { self?.indicatorsChanged(indicators) }
            }
            .store(in: &cancellables)
    }

    /// Needs-input is decided one main-queue hop later: the attention
    /// item that caused it is published before it is stored, and its own
    /// desktop notification must be seen to avoid a duplicate.
    func handle(_ event: ChatStatusEvent) {
        switch event {
        case .needsInput:
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.decideAndPost(event) }
            }
        case .failed, .finished:
            decideAndPost(event)
        }
    }

    /// The end of a turn in a flagged chat. It waits one main-queue hop: it
    /// is published while the run is still being wrapped up, before the reply
    /// is final and before a queued message starts the next one.
    private func turnEnded(_ sessionId: UUID, _ outcome: ChatReplyEnd.Outcome) {
        guard flags.isFlagged(sessionId) else { return }
        switch outcome {
        case .failed: return
        case .stopped:
            // Stopped on purpose: nothing to say, then or later.
            if let reply = latestReply(sessionId) { flags.noteSeen(reply.key, in: sessionId) }
        case .done:
            let isLinkedSubagent = monitor?.parent(of: sessionId) != nil
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.replyFinished(sessionId, isLinkedSubagent: isLinkedSubagent) }
            }
        }
    }

    private func context(for sessionId: UUID, isViewing: Bool) -> ChatStatusNotificationPolicy.Context {
        ChatStatusNotificationPolicy.Context(
            isEnabled: isEnabled(),
            isViewing: isViewing,
            hasDesktopAttention: monitor?.hasDesktopAttention(for: sessionId) ?? false,
            isLinkedSubagent: monitor?.parent(of: sessionId) != nil,
            isFlagged: flags.isFlagged(sessionId),
            isDelegated: flags.isFlagged(sessionId) && isDelegated(sessionId)
        )
    }

    private func replyFinished(_ sessionId: UUID, isLinkedSubagent: Bool) {
        // The next reply has begun, or the chat shows that it failed or waits
        // for the user. Work still going in the background doesn't hold it.
        guard let monitor, !monitor.isReplying(sessionId), monitor.status(for: sessionId) != .waitingForInput,
            monitor.failures[sessionId] == nil, let reply = latestReply(sessionId)
        else { return }
        var context = context(for: sessionId, isViewing: isShowing(sessionId))
        context.isLinkedSubagent = context.isLinkedSubagent || isLinkedSubagent
        let notifies = ChatStatusNotificationPolicy.notifiesReply(context)
        guard flags.noteReply(reply.key, in: sessionId, unread: notifies), notifies else { return }
        let preview = ChatReplyPreview.plainText(reply.text)
        post(.reply(preview: preview.isEmpty ? L("New reply") : preview), sessionId: sessionId)
    }

    /// Flags or unflags the chat. The reply already there counts as seen.
    func setNotify(_ notify: Bool, for sessionId: UUID) {
        flags.setFlagged(notify, for: sessionId, seenReply: notify ? latestReply(sessionId)?.key : nil)
    }

    /// The chat's finished reply, from its live copy or the store.
    static func storedReply(_ sessionId: UUID) -> ChatReplyPreview.Reply? {
        let live =
            ChatWindowManager.shared.sessions(forSessionId: sessionId).first
            ?? LiveChatSessionRegistry.shared.registeredSession(for: sessionId)
        if let live, !live.turns.isEmpty {
            return ChatReplyPreview.reply(in: live.turns.map { ($0.id, $0.role, $0.content) })
        }
        let turns = ChatSessionStore.load(id: sessionId)?.turns ?? []
        return ChatReplyPreview.reply(in: turns.map { ($0.id, $0.role, $0.content) })
    }

    private func unreadChanged(_ unread: Set<UUID>) {
        let read = unreadIds.subtracting(unread)
        let changed = unread.count != unreadIds.count
        unreadIds = unread
        if !read.isEmpty { remover(read.map(Self.identifier)) }
        if changed { badge(unread.isEmpty ? nil : String(unread.count)) }
    }

    func decideAndPost(_ event: ChatStatusEvent) {
        let sessionId = event.sessionId
        let context = context(for: sessionId, isViewing: isViewing(sessionId))
        // A still-waiting chat that was answered meanwhile has nothing to say.
        if case .needsInput = event, let monitor, monitor.status(for: sessionId) != .waitingForInput { return }
        guard let kind = policy.decide(event, context: context) else { return }
        post(kind, sessionId: sessionId)
    }

    private func indicatorsChanged(_ indicators: [UUID: SessionActivityMonitor.Status]) {
        for sessionId in policy.notified.keys where policy.indicatorChanged(sessionId, to: indicators[sessionId]) {
            remover([Self.identifier(sessionId)])
        }
    }

    private func post(_ kind: ChatStatusNotificationPolicy.Kind, sessionId: UUID) {
        let request = Self.request(kind, sessionId: sessionId, title: chatTitle(sessionId))
        if authorization == nil { authorization = Task { await authorize() } }
        let authorization = authorization
        Task { @MainActor [weak self] in
            guard await authorization?.value == true, let self else { return }
            // Opened while permission was being asked.
            if case .reply = kind, !self.flags.isUnread(sessionId) { return }
            self.poster(request)
        }
    }

    static func identifier(_ sessionId: UUID) -> String { "chat-status-\(sessionId.uuidString)" }

    /// One notification per chat: a newer one replaces the older.
    static func request(
        _ kind: ChatStatusNotificationPolicy.Kind,
        sessionId: UUID,
        title: String
    ) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        switch kind {
        case .needsInput: content.body = L("Needs your input")
        case .failed(let reason): content.body = L("Failed: \(reason)")
        case .reply(let preview): content.body = preview
        }
        content.userInfo = [userInfoKey: sessionId.uuidString]
        content.threadIdentifier = sessionId.uuidString
        content.sound = .default
        return UNNotificationRequest(identifier: identifier(sessionId), content: content, trigger: nil)
    }

    /// Click handler: opens the chat. False when the notification isn't one.
    nonisolated static func handle(userInfo: [AnyHashable: Any]) -> Bool {
        guard let raw = userInfo[userInfoKey] as? String, let sessionId = UUID(uuidString: raw) else { return false }
        Task { @MainActor in
            // Seen by the click: the window it opens isn't always focused.
            shared.flags.markRead(sessionId)
            open(sessionId)
        }
        return true
    }

    /// Brings the chat forward: its open tab, a window that has it, a
    /// running task's window, or a new window on the saved chat.
    static func open(_ sessionId: UUID) {
        let windows = ChatWindowManager.shared
        if windows.revealOpenSession(sessionId) != nil { return }
        if let window = windows.findWindow(bySessionId: sessionId) {
            windows.showWindow(id: window.id)
        } else if BackgroundTaskManager.shared.taskState(for: sessionId) != nil {
            BackgroundTaskManager.shared.openTaskWindowIfPresent(sessionId)
        } else if let data = ChatSessionStore.load(id: sessionId) {
            windows.createWindow(agentId: data.agentId, sessionData: data)
        }
    }
}
