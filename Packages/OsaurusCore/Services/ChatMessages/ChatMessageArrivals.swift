//
//  ChatMessageArrivals.swift
//  osaurus
//
//  Numbers the phone's messages in the order their requests arrive, before
//  any of the work that can take one longer than the next (reading a PDF,
//  the disk). A chat's later message waits until every earlier request has
//  been accepted or refused, so a slow one is not overtaken.
//

import Foundation
import os

final class ChatMessageArrivals: Sendable {
    static let shared = ChatMessageArrivals()

    private struct State {
        var last: Int64 = 0
        var open: [UUID: Set<Int64>] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The place in line of a request for `chat` that just arrived.
    func take(chat: UUID) -> Int64 {
        state.withLock { state in
            // Past every number given before a relaunch, read or not yet.
            state.last = max(state.last + 1, Int64(Date().timeIntervalSince1970 * 1_000_000))
            state.open[chat, default: []].insert(state.last)
            return state.last
        }
    }

    /// The request was accepted or refused.
    func finish(_ number: Int64, chat: UUID) {
        state.withLock { state in
            state.open[chat]?.remove(number)
            if state.open[chat]?.isEmpty == true { state.open[chat] = nil }
        }
    }

    func hasEarlier(than number: Int64, chat: UUID) -> Bool {
        state.withLock { $0.open[chat]?.contains { $0 < number } ?? false }
    }

    /// Numbers up to `number` are taken (messages read from disk).
    func skip(past number: Int64) {
        state.withLock { $0.last = max($0.last, number) }
    }
}
