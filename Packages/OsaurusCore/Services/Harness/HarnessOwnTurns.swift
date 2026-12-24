//
//  HarnessOwnTurns.swift
//  osaurus
//
//  Turns a harness starts by itself (Claude Code answering a finished
//  background task). Each is shown and saved as a reply in its chat, through
//  the run path every reply takes.
//

import Foundation

/// A turn a harness started itself. Its session keeps the events until the
/// chat claims them.
struct HarnessOwnTurn: Sendable {
    let id: UUID
    let session: HarnessSession

    var chatId: UUID { session.chatId }
}

/// Hands these turns to their chats, open or closed, one at a time. A busy
/// chat gets its turn when it is free.
@MainActor
enum HarnessOwnTurns {
    private static let retryInterval: Duration = .seconds(2)

    private static var waiting: [UUID: [HarnessOwnTurn]] = [:]
    private static var offering: Set<UUID> = []
    private static var retryTask: Task<Void, Never>?

    /// Detached, so the run gets none of the task-locals of the one that
    /// launched the process.
    nonisolated static func report(_ turn: HarnessOwnTurn) {
        Task.detached { await add(turn) }
    }

    private static func add(_ turn: HarnessOwnTurn) {
        waiting[turn.chatId, default: []].append(turn)
        offer(to: turn.chatId)
    }

    /// A chat may have become free.
    static func retry() {
        for chatId in waiting.keys { offer(to: chatId) }
    }

    private static func offer(to chatId: UUID) {
        guard offering.insert(chatId).inserted else { return }
        Task.detached { await deliver(to: chatId) }
    }

    private static func deliver(to chatId: UUID) async {
        defer { offering.remove(chatId) }
        while let turn = waiting[chatId]?.first {
            if await turn.session.isUnclaimed(turn.id), await HostTurnDelivery.offer(turn) == .busy {
                scheduleRetry()
                return
            }
            waiting[chatId]?.removeFirst()
        }
        waiting[chatId] = nil
    }

    private static func scheduleRetry() {
        guard retryTask == nil else { return }
        retryTask = Task.detached {
            try? await Task.sleep(for: retryInterval)
            await retryNow()
        }
    }

    private static func retryNow() {
        retryTask = nil
        retry()
    }
}
