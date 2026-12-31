//
//  HarnessBackgroundActivity.swift
//  osaurus
//
//  Whether a chat's harness process is still doing work outside a turn
//  Osaurus started: background tasks it reported (Claude Code's
//  `background_tasks_changed`), or a turn it began on its own to handle a
//  finished background task. The chat's running ring stays on while either
//  holds and stops when neither does.
//

import Foundation
import os

/// Pure state for one harness process. `HarnessSession` feeds it every
/// decoded event and the codec's live task set, and reports `isActive`
/// changes.
struct HarnessBackgroundActivity: Equatable, Sendable {
    /// Background task ids the harness reported still live.
    private(set) var liveTaskIds: Set<String> = []
    /// The harness is streaming a turn nobody in Osaurus sent (a follow-up
    /// to a finished background task) and hasn't ended it yet.
    private(set) var unpromptedTurn = false
    /// A background task ended and the harness owes a turn answering it.
    /// Bridges the gap between the task leaving the live set and that
    /// turn's first output.
    private(set) var followUpPending = false

    var isActive: Bool { !liveTaskIds.isEmpty || unpromptedTurn || followUpPending }

    /// The codec's view after a line: the full live set, and whether a
    /// follow-up turn is owed. A follow-up owed while a turn Osaurus sent is
    /// open is answered inside that turn.
    mutating func noteCodec(liveTasks: Set<String>, awaitsFollowUp: Bool, duringTurn: Bool) {
        liveTaskIds = liveTasks
        followUpPending = awaitsFollowUp && !duringTurn
    }

    /// `duringTurn` is whether a turn Osaurus sent is open. Output outside
    /// one starts an unprompted turn; its end, or a turn Osaurus sends,
    /// closes it.
    mutating func note(_ event: HarnessEvent, duringTurn: Bool) {
        if duringTurn {
            unpromptedTurn = false
            return
        }
        switch event {
        case .text, .reasoning, .toolStarted, .toolFinished:
            unpromptedTurn = true
        case .turnCompleted, .turnFailed, .ownTurnEnded:
            unpromptedTurn = false
        case .notice, .dialog, .stats, .contextUsage, .fastModeUnavailable, .messageTaken, .toolArguments,
            .toolResult:
            break
        }
    }

    /// The process is gone: nothing it started can still be reported.
    mutating func reset() {
        self = HarnessBackgroundActivity()
    }
}

/// Delivers harness background activity to `SessionActivityMonitor` on the
/// main actor. Reports hop actors through unstructured tasks, which may run
/// out of order, so each takes a number from one app-wide counter when it is
/// made and an older one is dropped.
@MainActor
enum HarnessActivityRelay {
    /// The job id the harness's background work is reported under.
    static let jobId = "harness"

    private nonisolated static let counter = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private static var lastSequence: [UUID: UInt64] = [:]

    /// Call in the order the states happened (one actor per chat does).
    nonisolated static func report(chatId: UUID, active: Bool) {
        let sequence = counter.withLock { value -> UInt64 in
            value += 1
            return value
        }
        Task { @MainActor in
            apply(chatId: chatId, active: active, sequence: sequence, monitor: .shared)
        }
    }

    private static var lastSubagentSequence: [UUID: UInt64] = [:]

    /// The harness's running subagents, ordered the same way.
    nonisolated static func reportSubagents(chatId: UUID, count: Int) {
        let sequence = counter.withLock { value -> UInt64 in
            value += 1
            return value
        }
        Task { @MainActor in
            applySubagents(chatId: chatId, count: count, sequence: sequence, store: .shared)
        }
    }

    static func applySubagents(chatId: UUID, count: Int, sequence: UInt64, store: RunningSubagentStore) {
        if let last = lastSubagentSequence[chatId], last >= sequence { return }
        lastSubagentSequence[chatId] = sequence
        store.reportHarness(chatId, count: count)
    }

    static func apply(chatId: UUID, active: Bool, sequence: UInt64, monitor: SessionActivityMonitor) {
        if let last = lastSequence[chatId], last >= sequence { return }
        lastSequence[chatId] = sequence
        monitor.reportBackgroundJob(chatId, jobId: jobId, running: active)
        // A reply that would restart the harness waited for this.
        if !active, monitor === SessionActivityMonitor.shared { HostTurnDelivery.nudge() }
    }
}
