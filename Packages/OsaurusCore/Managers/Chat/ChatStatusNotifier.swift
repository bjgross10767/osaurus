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
    /// Posts and removals; replaced in tests.
    var poster: (UNNotificationRequest) -> Void = { NotificationService.shared.add($0) }
    var remover: ([String]) -> Void = { NotificationService.shared.removeDelivered(identifiers: $0) }

    private(set) var policy = ChatStatusNotificationPolicy()
    private var monitor: SessionActivityMonitor?
    private var cancellables: Set<AnyCancellable> = []
    private var authorization: Task<Bool, Never>?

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
        if case .needsInput = event {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.decideAndPost(event) }
            }
        } else {
            decideAndPost(event)
        }
    }

    func decideAndPost(_ event: ChatStatusEvent) {
        let sessionId = event.sessionId
        let context = ChatStatusNotificationPolicy.Context(
            isEnabled: isEnabled(),
            isViewing: isViewing(sessionId),
            hasDesktopAttention: monitor?.hasDesktopAttention(for: sessionId) ?? false,
            isLinkedSubagent: monitor?.parent(of: sessionId) != nil
        )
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
        }
        content.userInfo = [userInfoKey: sessionId.uuidString]
        content.threadIdentifier = sessionId.uuidString
        content.sound = .default
        return UNNotificationRequest(identifier: identifier(sessionId), content: content, trigger: nil)
    }

    /// Click handler: opens the chat. False when the notification isn't one.
    nonisolated static func handle(userInfo: [AnyHashable: Any]) -> Bool {
        guard let raw = userInfo[userInfoKey] as? String, let sessionId = UUID(uuidString: raw) else { return false }
        Task { @MainActor in open(sessionId) }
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
