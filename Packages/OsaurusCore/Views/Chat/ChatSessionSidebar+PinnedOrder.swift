//
//  ChatSessionSidebar+PinnedOrder.swift
//  osaurus
//
//  The Pinned group's own order: pure ordering rules, the stored text for
//  them, and the drop target the rows use. Dragging only reorders chats
//  already pinned; it never pins, unpins or moves a chat.
//

import SwiftUI
import UniformTypeIdentifiers

extension ChatSessionSidebar {
    /// Prefix of the drag payload, so text dragged in from elsewhere is
    /// never taken for a pinned row.
    nonisolated static let pinnedDragPrefix = "osaurus.pinned-chat:"

    /// Pure rule (testable): `items` (newest first) in the saved order.
    /// Chats missing from the saved list, pinned since, come first in their
    /// incoming order; saved ids no longer present are dropped.
    nonisolated static func pinnedOrdered<Item: Identifiable>(
        _ items: [Item],
        saved: [UUID]
    ) -> [Item] where Item.ID == UUID {
        let rank = Dictionary(saved.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let fresh = items.filter { rank[$0.id] == nil }
        let known = items.filter { rank[$0.id] != nil }.sorted { rank[$0.id]! < rank[$1.id]! }
        return fresh + known
    }

    /// Pure rule (testable): `id` moved so it sits at `index` of the result
    /// (clamped). An id not in the list leaves it unchanged.
    nonisolated static func pinnedMoving(_ ids: [UUID], id: UUID, to index: Int) -> [UUID] {
        guard let from = ids.firstIndex(of: id) else { return ids }
        var result = ids
        result.remove(at: from)
        result.insert(id, at: max(0, min(index, result.count)))
        return result
    }

    /// Pure rule (testable): `id` moved one place up (-1) or down (+1),
    /// staying put at either end.
    nonisolated static func pinnedMoving(_ ids: [UUID], id: UUID, by delta: Int) -> [UUID] {
        guard let from = ids.firstIndex(of: id) else { return ids }
        let target = from + delta
        guard ids.indices.contains(target) else { return ids }
        return pinnedMoving(ids, id: id, to: target)
    }

    /// Stored order: comma-separated ids, first to last, repeats dropped.
    nonisolated static func encodeOrderedIds(_ ids: [UUID]) -> String {
        var seen = Set<UUID>()
        return ids.filter { seen.insert($0).inserted }.map(\.uuidString).joined(separator: ",")
    }

    nonisolated static func decodeOrderedIds(_ text: String) -> [UUID] {
        var seen = Set<UUID>()
        return text.split(separator: ",").compactMap { UUID(uuidString: String($0)) }
            .filter { seen.insert($0).inserted }
    }

    /// The pinned chat id carried by a drag payload, if it is one.
    nonisolated static func pinnedDragId(from payload: String) -> UUID? {
        guard payload.hasPrefix(pinnedDragPrefix) else { return nil }
        return UUID(uuidString: String(payload.dropFirst(pinnedDragPrefix.count)))
    }
}

/// Drop target of one pinned row: dropping a pinned row on it moves the
/// dragged chat to this row's place. Anything else is refused.
struct PinnedRowDropDelegate: DropDelegate {
    let rowId: UUID
    @Binding var targetId: UUID?
    let onMove: @MainActor @Sendable (UUID, UUID) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.plainText])
    }

    func dropEntered(info: DropInfo) { targetId = rowId }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func dropExited(info: DropInfo) {
        if targetId == rowId { targetId = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        targetId = nil
        guard let provider = info.itemProviders(for: [.plainText]).first else { return false }
        let rowId = rowId
        let onMove = onMove
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String, let dragged = ChatSessionSidebar.pinnedDragId(from: text) else {
                return
            }
            Task { @MainActor in onMove(dragged, rowId) }
        }
        return true
    }
}
