//
//  ChatStatusNotifierTests.swift
//  osaurusTests
//
//  When a chat's status becomes a macOS notification: only for a chat the
//  user isn't looking at, only when it fails or needs input, once per state
//  change, never with the setting off, and never twice for a question the
//  attention system already put on the desktop.
//

import Combine
import Foundation
import Testing
import UserNotifications

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct ChatStatusNotifierTests {

    private let on = ChatStatusNotificationPolicy.Context(isEnabled: true, isViewing: false)

    private func failed(_ id: UUID, _ reason: String = "Provider down") -> ChatStatusEvent {
        .failed(sessionId: id, failure: ChatTurnFailure(kind: .modelError, reason: reason))
    }

    // MARK: - Policy

    @Test
    func notViewing_failureAndQuestionNotify() {
        var policy = ChatStatusNotificationPolicy()
        let a = UUID()
        let b = UUID()
        let r1 = policy.decide(failed(a), context: on)
        #expect(r1 == .failed(reason: "Provider down"))
        let r2 = policy.decide(.needsInput(sessionId: b), context: on)
        #expect(r2 == .needsInput)
    }

    @Test
    func viewing_neverNotifies() {
        var policy = ChatStatusNotificationPolicy()
        let id = UUID()
        var viewing = on
        viewing.isViewing = true
        let r3 = policy.decide(failed(id), context: viewing)
        #expect(r3 == nil)
        let r4 = policy.decide(.needsInput(sessionId: id), context: viewing)
        #expect(r4 == nil)
        // Not recorded either: looking away, the next change still notifies.
        let r5 = policy.decide(failed(id), context: on)
        #expect(r5 != nil)
    }

    @Test
    func settingOff_neverNotifies() {
        var policy = ChatStatusNotificationPolicy()
        let id = UUID()
        let off = ChatStatusNotificationPolicy.Context(isEnabled: false, isViewing: false)
        let r6 = policy.decide(failed(id), context: off)
        #expect(r6 == nil)
        let r7 = policy.decide(.needsInput(sessionId: id), context: off)
        #expect(r7 == nil)
    }

    @Test
    func finishedTurn_neverNotifies() {
        var policy = ChatStatusNotificationPolicy()
        let finished = policy.decide(.finished(sessionId: UUID()), context: on)
        #expect(finished == nil)
    }

    @Test
    func sameState_notifiesOnce() {
        var policy = ChatStatusNotificationPolicy()
        let id = UUID()
        let r8 = policy.decide(failed(id), context: on)
        #expect(r8 != nil)
        let r9 = policy.decide(failed(id, "Another reason"), context: on)
        #expect(r9 == nil)
        let r10 = policy.decide(.needsInput(sessionId: id), context: on)
        #expect(r10 == .needsInput, "a new state notifies")
        let r11 = policy.decide(.needsInput(sessionId: id), context: on)
        #expect(r11 == nil)
    }

    @Test
    func leavingTheState_letsTheNextChangeNotify() {
        var policy = ChatStatusNotificationPolicy()
        let id = UUID()
        let r12 = policy.decide(failed(id), context: on)
        #expect(r12 != nil)

        // Still failed (a new reason): nothing to reset.
        let r13 = policy.indicatorChanged(id, to: .failed(reason: "other"))
        #expect(!r13)
        // Opened (the red X cleared) or a new turn started.
        let r14 = policy.indicatorChanged(id, to: .working)
        #expect(r14)
        let r15 = policy.decide(failed(id), context: on)
        #expect(r15 != nil)
    }

    @Test
    func questionAlreadyOnTheDesktop_isNotRepeated() {
        var policy = ChatStatusNotificationPolicy()
        let id = UUID()
        var delivered = on
        delivered.hasDesktopAttention = true
        let r16 = policy.decide(.needsInput(sessionId: id), context: delivered)
        #expect(r16 == nil)
        // A failure is never covered by an attention notification.
        let r17 = policy.decide(failed(id), context: delivered)
        #expect(r17 != nil)
    }

    @Test
    func linkedSubagent_isReportedThroughItsParent() {
        var policy = ChatStatusNotificationPolicy()
        var child = on
        child.isLinkedSubagent = true
        let question = policy.decide(.needsInput(sessionId: UUID()), context: child)
        let failure = policy.decide(failed(UUID()), context: child)
        #expect(question == nil)
        #expect(failure == nil)
    }

    // MARK: - Notifier

    private func makeNotifier(
        monitor: SessionActivityMonitor,
        enabled: Bool = true,
        viewing: Set<UUID> = []
    ) -> (ChatStatusNotifier, Box) {
        let box = Box()
        let notifier = ChatStatusNotifier()
        notifier.isEnabled = { enabled }
        notifier.isViewing = { viewing.contains($0) }
        notifier.chatTitle = { _ in "Quarterly report" }
        notifier.authorize = {
            box.authorizations += 1
            return true
        }
        notifier.poster = { box.posted.append($0) }
        notifier.remover = { box.removed.append(contentsOf: $0) }
        notifier.start(monitor: monitor)
        return (notifier, box)
    }

    final class Box {
        var posted: [UNNotificationRequest] = []
        var removed: [String] = []
        var authorizations = 0
    }

    private func settle(_ until: @escaping () -> Bool) async throws {
        for _ in 0 ..< 100 where !until() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @Test
    func notifier_postsAFailureWithTheChatTitleAndOpensIt() async throws {
        let monitor = SessionActivityMonitor()
        let (notifier, box) = makeNotifier(monitor: monitor)
        let id = UUID()

        monitor.recordFailure(id, ChatTurnFailure(kind: .harnessError, reason: "Claude Code exited"))
        try await settle { !box.posted.isEmpty }

        let request = try #require(box.posted.first)
        #expect(request.identifier == ChatStatusNotifier.identifier(id))
        #expect(request.content.title == "Quarterly report")
        #expect(request.content.body.contains("Claude Code exited"))
        #expect(request.content.userInfo[ChatStatusNotifier.userInfoKey] as? String == id.uuidString)
        #expect(box.authorizations == 1, "permission is asked on first need")

        // Opened: the red X clears and so does its notification.
        monitor.noteViewing(id)
        #expect(box.removed == [ChatStatusNotifier.identifier(id)])
        withExtendedLifetime(notifier) {}
    }

    @Test
    func notifier_postsNeedsInputOnceWhileWaiting() async throws {
        let monitor = SessionActivityMonitor()
        let (notifier, box) = makeNotifier(monitor: monitor)
        let id = UUID()

        monitor.reportSession(id, status: .waitingForInput)
        try await settle { !box.posted.isEmpty }
        #expect(box.posted.count == 1)
        #expect(box.posted.first?.content.body == L("Needs your input"))

        // A second source of waiting is the same state: no repeat.
        monitor.reportAttention(waitingSessionIds: [id])
        monitor.reportAttention(waitingSessionIds: [])
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(box.posted.count == 1)
        withExtendedLifetime(notifier) {}
    }

    @Test
    func notifier_staysQuietForTheViewedChatAndWithTheSettingOff() async throws {
        let viewedId = UUID()
        let monitor = SessionActivityMonitor()
        let (viewedNotifier, viewedBox) = makeNotifier(monitor: monitor, viewing: [viewedId])
        monitor.reportSession(viewedId, status: .waitingForInput)

        let quietMonitor = SessionActivityMonitor()
        let (offNotifier, offBox) = makeNotifier(monitor: quietMonitor, enabled: false)
        quietMonitor.recordFailure(UUID(), ChatTurnFailure(kind: .modelError, reason: "x"))
        quietMonitor.reportSession(UUID(), status: .waitingForInput)

        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(viewedBox.posted.isEmpty)
        #expect(offBox.posted.isEmpty)
        #expect(offBox.authorizations == 0, "nothing due, nothing asked")
        withExtendedLifetime((viewedNotifier, offNotifier)) {}
    }

    @Test
    func notifier_skipsAQuestionTheDesktopChannelDelivered() async throws {
        let center = AttentionCenter()
        center.preferences = { .default }
        let desktop = RecordingChannel()
        center.register(desktop)
        let monitor = SessionActivityMonitor(attention: center)
        let (notifier, box) = makeNotifier(monitor: monitor)
        let id = UUID()

        _ = center.raise(AttentionItem(kind: .clarification, sessionId: id, title: "Which folder?")) { _ in }
        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(desktop.delivered == 1)
        #expect(box.posted.isEmpty)
        withExtendedLifetime(notifier) {}
    }

    @Test
    func clickRouting_recognizesOnlyChatStatusNotifications() {
        #expect(!ChatStatusNotifier.handle(userInfo: ["attentionId": UUID().uuidString]))
        #expect(!ChatStatusNotifier.handle(userInfo: [ChatStatusNotifier.userInfoKey: "not-a-uuid"]))
    }

    @Test
    func preferences_defaultOnAndDecodeOlderFiles() throws {
        #expect(NotificationPreferences.default.chatStatusDesktop)
        let old = #"{"routes":{},"desktopOnlyWhenInactive":false}"#
        let decoded = try JSONDecoder().decode(NotificationPreferences.self, from: Data(old.utf8))
        #expect(decoded.chatStatusDesktop)
        var prefs = decoded
        prefs.chatStatusDesktop = false
        let round = try JSONDecoder().decode(
            NotificationPreferences.self,
            from: JSONEncoder().encode(prefs)
        )
        #expect(!round.chatStatusDesktop)
    }
}

/// Stands in for the desktop channel: delivers everything it is offered.
@MainActor
private final class RecordingChannel: NotificationChannel {
    let id = NotificationChannelID.desktop
    var delivered = 0
    func supports(_ kind: AttentionKind) -> Bool { true }
    func shouldDeliver(_ item: AttentionItem) -> Bool { true }
    func deliver(_ item: AttentionItem) { delivered += 1 }
    func retract(_ item: AttentionItem) {}
}
