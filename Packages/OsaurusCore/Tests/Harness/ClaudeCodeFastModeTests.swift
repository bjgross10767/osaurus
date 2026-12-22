//
//  ClaudeCodeFastModeTests.swift
//  osaurusTests
//
//  `/fast` in a Claude Code harness chat: parsing, which chats take it, the
//  merged `--settings` at launch, per-chat persistence, and the notices.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Claude Code fast mode command")
struct ClaudeCodeFastModeCommandTests {
    @Test func parsesToggleOnAndOff() {
        #expect(ClaudeCodeFastMode.parse("/fast") == .toggle)
        #expect(ClaudeCodeFastMode.parse("/fast on") == .on)
        #expect(ClaudeCodeFastMode.parse("/fast off") == .off)
    }

    @Test func ignoresCaseAndWhitespace() {
        #expect(ClaudeCodeFastMode.parse("  /FAST  ") == .toggle)
        #expect(ClaudeCodeFastMode.parse("/Fast ON") == .on)
        #expect(ClaudeCodeFastMode.parse("\n/fast   Off\t") == .off)
    }

    @Test func leavesOtherTextAlone() {
        let others = [
            "/faster", "please /fast", "/fast now", "/fast on please", "fast", "/fas", "", "/ fast", "/fasting on",
        ]
        for text in others {
            #expect(ClaudeCodeFastMode.parse(text) == nil, "\(text)")
        }
    }

    @Test func onlyClaudeCodeHarnessChatsTakeTheCommand() {
        let claude = HarnessSelection.resolved(.builtInClaudeCode)
        let pi = HarnessSelection.resolved(HarnessRuntime(name: "Pi", kind: .piRPC))
        #expect(ClaudeCodeFastMode.command(for: "/fast on", harness: claude) == .on)
        #expect(ClaudeCodeFastMode.command(for: "/fast on", harness: nil) == nil, "built-in loop chat")
        #expect(ClaudeCodeFastMode.command(for: "/fast on", harness: pi) == nil, "another harness")
        #expect(ClaudeCodeFastMode.command(for: "/fast", harness: .missing(UUID())) == nil, "runtime deleted")
        #expect(ClaudeCodeFastMode.command(for: "/faster", harness: claude) == nil)
    }

    @Test func resolvesAgainstCurrentState() {
        #expect(ClaudeCodeFastMode.resolve(.toggle, current: false))
        #expect(!ClaudeCodeFastMode.resolve(.toggle, current: true))
        #expect(ClaudeCodeFastMode.resolve(.on, current: true))
        #expect(!ClaudeCodeFastMode.resolve(.off, current: false))
    }
}

@Suite("Claude Code fast mode notices")
struct ClaudeCodeFastModeNoticeTests {
    private let empty = ClaudeCodeFastMode.HistorySize(messages: 0, approximateTokens: 0)
    private let history = ClaudeCodeFastMode.HistorySize(messages: 12, approximateTokens: 8_400)

    private func isWarning(_ text: String) -> Bool {
        text.hasPrefix("Warning: fast mode keeps its own cache")
    }

    @Test func warningLeadsWhenTheChatHasHistory() {
        let notices = ClaudeCodeFastMode.notices(enabled: true, changed: true, firstEnable: false, history: history)
        #expect(notices.count == 2)
        #expect(isWarning(notices[0]))
        #expect(notices[0].contains("about 12 messages, ~8,400 tokens"))
        #expect(notices[0].contains("start a new chat or /clear"))
        #expect(notices[1] == "Fast mode ON ↯")
    }

    @Test func noWarningInAnEmptyChat() {
        let notices = ClaudeCodeFastMode.notices(enabled: true, changed: true, firstEnable: true, history: empty)
        #expect(notices.first == "Fast mode ON ↯")
        #expect(!notices.contains(where: isWarning))
        #expect(notices.last?.hasPrefix("Fast mode bills to usage credits only") == true)
    }

    @MainActor @Test func warningShowsAgainOnALaterToggle() throws {
        let directory = try HarnessFixtures.temporaryDirectory("fast-mode-rewarn")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClaudeCodeFastModeStore(directory: directory)
        let chat = UUID()
        var warnings = 0
        var billingNotes = 0
        for command in [ClaudeCodeFastMode.Command.on, .off, .toggle] {
            let change = store.apply(command, chatId: chat)
            let notices = ClaudeCodeFastMode.notices(
                enabled: change.enabled,
                changed: change.changed,
                firstEnable: change.firstEnable,
                history: history
            )
            warnings += notices.filter(isWarning).count
            billingNotes += notices.filter { $0.hasPrefix("Fast mode bills to usage credits only") }.count
        }
        #expect(warnings == 2, "every turn-on in a chat with history warns")
        #expect(billingNotes == 1, "the usage-credits note is first-use only")
        #expect(store.isEnabled(chatId: chat))
    }

    @Test func turningOffMentionsOneMoreBillAtNormalPrices() {
        let withHistory = ClaudeCodeFastMode.notices(
            enabled: false,
            changed: true,
            firstEnable: false,
            history: history
        )
        #expect(withHistory.first == "Fast mode OFF")
        #expect(withHistory.count == 2)
        #expect(withHistory[1].contains("normal prices"))
        let emptyChat = ClaudeCodeFastMode.notices(enabled: false, changed: true, firstEnable: false, history: empty)
        #expect(emptyChat == ["Fast mode OFF"])
    }

    @Test func unchangedStateSaysSoWithoutWarning() {
        let alreadyOn = ClaudeCodeFastMode.notices(enabled: true, changed: false, firstEnable: false, history: history)
        let alreadyOff = ClaudeCodeFastMode.notices(
            enabled: false,
            changed: false,
            firstEnable: false,
            history: history
        )
        #expect(alreadyOn == ["Fast mode is already ON ↯"])
        #expect(alreadyOff == ["Fast mode is already OFF"])
    }

    @Test func sizeHintIsSingularForOneMessage() {
        let hint = ClaudeCodeFastMode.sizeHint(.init(messages: 1, approximateTokens: 40))
        #expect(hint == "about 1 message, ~40 tokens")
    }
}

@Suite("Claude Code fast mode store")
@MainActor
struct ClaudeCodeFastModeStoreTests {
    @Test func defaultsOffAndRoundTripsThroughDisk() throws {
        let directory = try HarnessFixtures.temporaryDirectory("fast-mode-store")
        defer { try? FileManager.default.removeItem(at: directory) }
        let chat = UUID()
        let other = UUID()

        let store = ClaudeCodeFastModeStore(directory: directory)
        #expect(!store.isEnabled(chatId: chat))
        let first = store.apply(.toggle, chatId: chat)
        #expect(first == .init(enabled: true, changed: true, firstEnable: true))

        let reopened = ClaudeCodeFastModeStore(directory: directory)
        #expect(reopened.isEnabled(chatId: chat))
        #expect(!reopened.isEnabled(chatId: other), "per chat")
        #expect(reopened.apply(.on, chatId: chat) == .init(enabled: true, changed: false, firstEnable: false))
        #expect(reopened.apply(.off, chatId: chat) == .init(enabled: false, changed: true, firstEnable: false))
        #expect(reopened.apply(.on, chatId: chat).firstEnable == false, "first-use note is not repeated")

        reopened.forget(chatId: chat)
        reopened.reloadForTesting()
        #expect(!reopened.isEnabled(chatId: chat))
    }

    @Test func unreadableFileStartsOff() throws {
        let directory = try HarnessFixtures.temporaryDirectory("fast-mode-corrupt")
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("not json".utf8).write(to: directory.appendingPathComponent("claude-code-fast-mode.json"))
        #expect(!ClaudeCodeFastModeStore(directory: directory).isEnabled(chatId: UUID()))
    }
}

@Suite("Claude Code fast mode launch")
struct ClaudeCodeFastModeLaunchTests {
    private func plan(
        fastMode: Bool,
        runtimeArguments: [String]? = nil,
        in directory: URL
    ) throws -> HarnessLaunchPlan {
        let runtime = HarnessRuntime(name: "Claude Code", kind: .claudeCode, arguments: runtimeArguments)
        var context = HarnessFixtures.context(
            runtime: runtime,
            workingDirectory: directory,
            sessionMode: .forceNew
        )
        context.fastMode = fastMode
        return try ClaudeCodeHarnessAdapter(runtime: runtime).launchPlan(context: context, token: nil)
    }

    private func settingsValues(_ arguments: [String]) -> [String] {
        arguments.indices.compactMap { index in
            arguments[index] == "--settings" && index + 1 < arguments.count ? arguments[index + 1] : nil
        }
    }

    private func json(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    @Test func addsSettingsOnlyWhenOn() throws {
        let directory = try HarnessFixtures.temporaryDirectory("fast-mode-launch")
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try plan(fastMode: false, in: directory)
        let on = try plan(fastMode: true, in: directory)
        defer { (off.temporaryFiles + on.temporaryFiles).forEach { try? FileManager.default.removeItem(at: $0) } }

        #expect(!off.spec.arguments.contains("--settings"))
        let values = settingsValues(on.spec.arguments)
        #expect(values.count == 1)
        #expect(json(values[0])["fastMode"] as? Bool == true)
    }

    @Test func mergesIntoRuntimeInlineSettings() throws {
        let directory = try HarnessFixtures.temporaryDirectory("fast-mode-inline")
        defer { try? FileManager.default.removeItem(at: directory) }
        let inline = #"{"model":"opus","permissions":{"deny":["Bash"]}}"#
        let on = try plan(fastMode: true, runtimeArguments: ["--settings", inline], in: directory)
        let off = try plan(fastMode: false, runtimeArguments: ["--settings", inline], in: directory)

        let values = settingsValues(on.spec.arguments)
        #expect(values.count == 1, "one --settings, never a second that could shadow the first")
        let merged = json(values[0])
        #expect(merged["fastMode"] as? Bool == true)
        #expect(merged["model"] as? String == "opus")
        #expect((merged["permissions"] as? [String: Any])?["deny"] as? [String] == ["Bash"])
        #expect(settingsValues(off.spec.arguments) == [inline], "off leaves the user's settings untouched")
    }

    @Test func mergesARuntimeSettingsFileIntoAPrivateCopy() throws {
        let directory = try HarnessFixtures.temporaryDirectory("fast-mode-file")
        defer { try? FileManager.default.removeItem(at: directory) }
        let userFile = directory.appendingPathComponent("user-settings.json")
        try Data(#"{"apiKeyHelper":"/bin/helper"}"#.utf8).write(to: userFile)

        let on = try plan(fastMode: true, runtimeArguments: ["--settings=\(userFile.path)"], in: directory)
        defer { on.temporaryFiles.forEach { try? FileManager.default.removeItem(at: $0) } }

        let joined = try #require(on.spec.arguments.first { $0.hasPrefix("--settings=") })
        let path = String(joined.dropFirst("--settings=".count))
        #expect(path != userFile.path, "the user's file is never rewritten")
        #expect(on.temporaryFiles.map(\.path).contains(path), "the merged copy is removed with the process")
        let merged = json(try String(contentsOfFile: path, encoding: .utf8))
        #expect(merged["fastMode"] as? Bool == true)
        #expect(merged["apiKeyHelper"] as? String == "/bin/helper")
        #expect(json(try String(contentsOf: userFile, encoding: .utf8))["fastMode"] == nil)
    }

    @Test func unreadableRuntimeSettingsAreKeptAsTheyAre() {
        let arguments = ["--settings", "/nonexistent/settings.json"]
        let merge = ClaudeCodeFastMode.mergingSettings(into: arguments, readFile: { _ in nil })
        #expect(merge.arguments == arguments)
        #expect(!merge.applied)
    }

    @Test func fastModeIsPartOfTheLaunchFingerprint() throws {
        let directory = try HarnessFixtures.temporaryDirectory("fast-mode-fingerprint")
        defer { try? FileManager.default.removeItem(at: directory) }
        var context = HarnessFixtures.context(runtime: .builtInClaudeCode, workingDirectory: directory)
        let before = context.fingerprint
        context.fastMode = true
        #expect(before != context.fingerprint, "a toggle relaunches the process before the next send")
    }
}
