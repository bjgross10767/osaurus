//
//  RunningSubagentStoreTests.swift
//  osaurusTests
//
//  The store behind the sidebar's subagent badge and the chat rows'
//  `running_subagents`.
//

import Combine
import Foundation
import Testing

@testable import OsaurusCore

@Suite("Running subagent store")
@MainActor
struct RunningSubagentStoreTests {

    @Test func runsAndHarnessCountsAddUpAndReturnToZero() {
        let store = RunningSubagentStore()
        let chat = UUID()
        let first = UUID()
        let second = UUID()
        store.began(first, chatId: chat)
        store.began(second, chatId: chat)
        store.reportHarness(chat, count: 1)
        #expect(store.count(for: chat) == 3)
        store.ended(first, chatId: chat)
        store.ended(second, chatId: chat)
        store.reportHarness(chat, count: 0)
        #expect(store.counts.isEmpty)
    }

    @Test func anEndThatArrivesFirstLeavesNothingRunning() {
        let store = RunningSubagentStore()
        let chat = UUID()
        let run = UUID()
        store.ended(run, chatId: chat)
        store.began(run, chatId: chat)
        #expect(store.counts.isEmpty)
    }

    @Test func publishesOnlyOnChange() {
        let store = RunningSubagentStore()
        let chat = UUID()
        var published = 0
        let watch = store.$counts.dropFirst().sink { _ in published += 1 }
        defer { watch.cancel() }
        store.reportHarness(chat, count: 0)
        store.reportHarness(chat, count: 2)
        store.reportHarness(chat, count: 2)
        #expect(published == 1)
    }

    @Test nonisolated func countingHoldsOneRunWhileTheBodyRuns() async {
        let store = await RunningSubagentStore()
        let chat = UUID()
        let during = await RunningSubagentStore.counting(chatId: chat, in: store) {
            for _ in 0 ..< 200 {
                if await store.count(for: chat) == 1 { return 1 }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return 0
        }
        #expect(during == 1)
        for _ in 0 ..< 200 where await store.count(for: chat) != 0 {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(await store.counts.isEmpty)
    }
}
