//
//  RunningSubagentStore.swift
//  osaurus
//
//  How many subagents each chat is running now: the one source for the
//  sidebar's badge and the chat API's `running_subagents`. A harness chat
//  reports a number (`HarnessActivityRelay`); Osaurus's own subagent runs
//  (`SubagentSession`) report their start and end. Rows observe this store,
//  not the sidebar, and it publishes only when a number changes.
//

import Foundation

@MainActor
final class RunningSubagentStore: ObservableObject {
    static let shared = RunningSubagentStore()

    /// Chats with at least one subagent running.
    @Published private(set) var counts: [UUID: Int] = [:]

    private var harness: [UUID: Int] = [:]
    private var runs: [UUID: Set<UUID>] = [:]
    /// Runs whose end arrived before their start: the two are sent from off
    /// the main actor, which doesn't promise their order.
    private var endedEarly: Set<UUID> = []

    func count(for chatId: UUID) -> Int { counts[chatId] ?? 0 }

    func reportHarness(_ chatId: UUID, count: Int) {
        harness[chatId] = count > 0 ? count : nil
        publish(chatId)
    }

    func began(_ run: UUID, chatId: UUID) {
        guard endedEarly.remove(run) == nil else { return }
        runs[chatId, default: []].insert(run)
        publish(chatId)
    }

    func ended(_ run: UUID, chatId: UUID) {
        guard runs[chatId]?.remove(run) != nil else {
            endedEarly.insert(run)
            return
        }
        if runs[chatId]?.isEmpty == true { runs[chatId] = nil }
        publish(chatId)
    }

    private func publish(_ chatId: UUID) {
        let count = (harness[chatId] ?? 0) + (runs[chatId]?.count ?? 0)
        guard counts[chatId] ?? 0 != count else { return }
        counts[chatId] = count > 0 ? count : nil
    }

    /// Counts `body` as one running subagent of `chatId`; nil counts nothing.
    nonisolated static func counting<T: Sendable>(
        chatId: UUID?,
        in store: RunningSubagentStore? = nil,
        _ body: () async -> T
    ) async -> T {
        guard let chatId else { return await body() }
        let run = UUID()
        Task { @MainActor in (store ?? .shared).began(run, chatId: chatId) }
        let result = await body()
        Task { @MainActor in (store ?? .shared).ended(run, chatId: chatId) }
        return result
    }
}
