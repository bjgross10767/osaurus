//
//  DockWindowList.swift
//  osaurus
//
//  The open chat windows at the top of the Dock icon's menu. AppKit lists
//  ordinary windows there by itself but leaves out panels, and every chat
//  window is one.
//

import Foundation

/// Titles, order and mark of the chat windows in the Dock menu.
enum DockWindowList {
    struct Window: Equatable {
        let id: UUID
        let title: String
        /// Whose chat it is; nil on a page that belongs to no agent.
        let agentName: String?
        let createdAt: Date
        /// On screen: not minimized, and not hidden with the hotkey.
        let isOnScreen: Bool
        /// Holds a flagged chat with a reply not yet seen.
        var hasUnread: Bool = false
    }

    struct Item: Equatable {
        let id: UUID
        let title: String
        /// The window in front, which gets the check mark.
        let isFront: Bool
    }

    static let maxTitleLength = 60

    /// One item per window, in the given order (most recently used first).
    /// Windows with the same title also name their agent; those still alike
    /// are numbered in the order they were opened. `otherWindowInFront`: an
    /// ordinary window, which AppKit lists and marks itself, is in front.
    static func items(for windows: [Window], otherWindowInFront: Bool = false) -> [Item] {
        let plain = windows.map { singleLine($0.title) }
        let named = zip(windows, plain).map { window, title in
            guard let agent = window.agentName, plain.filter({ $0 == title }).count > 1 else { return title }
            return L("\(title) (\(singleLine(agent)))")
        }
        let front = otherWindowInFront ? nil : windows.firstIndex(where: \.isOnScreen)
        return windows.indices.map { index in
            let openedBefore = windows.indices.filter { other in
                named[other] == named[index]
                    && (windows[other].createdAt, windows[other].id.uuidString)
                        < (windows[index].createdAt, windows[index].id.uuidString)
            }
            let title = openedBefore.isEmpty ? named[index] : "\(named[index]) \(openedBefore.count + 1)"
            return Item(
                id: windows[index].id,
                title: windows[index].hasUnread ? "• \(title)" : title,
                isFront: index == front
            )
        }
    }

    private static func singleLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > maxTitleLength ? line.prefix(maxTitleLength - 1) + "…" : line
    }
}
