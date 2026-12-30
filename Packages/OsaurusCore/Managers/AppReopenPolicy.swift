//
//  AppReopenPolicy.swift
//  osaurus
//
//  What reopening the running app does: a Dock icon click opens a new chat
//  window, anything else brings back the window the person was last
//  looking at, as they left it.
//

import AppKit

/// What an app reopen does, and which window launch or a reopen brings back.
enum AppReopenPolicy {
    enum Action: Equatable {
        case onboarding, newWindow, lastWindow
    }

    static let dockBundleID = "com.apple.dock"

    /// macOS sends the same reopen event for a Dock icon click, for
    /// `open -a` and, right after its own callback, for a notification
    /// click. Only the Dock opens a window: a notification has already
    /// brought its chat forward.
    static func action(senderBundleID: String?, onboardingPending: Bool) -> Action {
        if onboardingPending { return .onboarding }
        return senderBundleID == dockBundleID ? .newWindow : .lastWindow
    }

    /// The app that sent the Apple event being handled. Only valid inside
    /// the event's own callback.
    @MainActor
    static func currentEventSenderBundleID() -> String? {
        guard
            let pid = NSAppleEventManager.shared().currentAppleEvent?
                .attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value
        else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    struct Candidate: Equatable {
        /// On screen (possibly behind other apps' windows).
        let isOnScreen: Bool
        let isMinimized: Bool
        /// A chat window. A chat hidden with the hotkey comes back; any
        /// other window that is neither on screen nor minimized counts as
        /// closed.
        let isChat: Bool
    }

    /// The index in `candidates` (most recently focused first) of the
    /// window to bring forward; nil when there is none and a chat opens.
    /// Only that window changes: other minimized windows stay in the Dock.
    static func pick(_ candidates: [Candidate]) -> Int? {
        candidates.firstIndex(where: \.isOnScreen)
            ?? candidates.firstIndex(where: \.isMinimized)
            ?? candidates.firstIndex(where: \.isChat)
    }
}

/// This app's windows in the order they last became key. AppKit's
/// `orderedWindows` leaves out panels, and every chat window is one, so
/// the Dock menu, a reopen and the hotkey keep their own record.
@MainActor
final class WindowFocusHistory: NSObject {
    static let shared = WindowFocusHistory()

    /// Most recent first.
    private var order: [ObjectIdentifier] = []
    private var isStarted = false

    func start() {
        guard !isStarted else { return }
        isStarted = true
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(windowDidBecomeKey(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(
            self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
    }

    func record(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        order.removeAll { $0 == id }
        order.insert(id, at: 0)
    }

    func forget(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        order.removeAll { $0 == id }
    }

    /// `windows`, most recently focused first; those never focused keep
    /// their given order after the rest.
    func mostRecentFirst(_ windows: [NSWindow]) -> [NSWindow] {
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        return windows.enumerated()
            .sorted {
                (rank[ObjectIdentifier($0.element)] ?? Int.max, $0.offset)
                    < (rank[ObjectIdentifier($1.element)] ?? Int.max, $1.offset)
            }
            .map(\.element)
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        record(window)
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        forget(window)
    }
}
