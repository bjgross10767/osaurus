//
//  ClaudeCodeFastMode.swift
//  osaurus
//
//  `/fast`, `/fast on` and `/fast off` in a Claude Code harness chat: parse
//  the command, and fold `"fastMode": true` into the launch's `--settings`.
//  A non-interactive session takes fast mode only from `--settings` at
//  start, so a change applies when the chat's process relaunches.
//

import Foundation

enum ClaudeCodeFastMode {
    enum Command: Equatable, Sendable {
        case toggle
        case on
        case off
    }

    /// The `--settings` key Claude Code reads for fast mode.
    static let settingsKey = "fastMode"

    /// `/fast`, `/fast on` or `/fast off`, case-insensitive and trimmed;
    /// nil for anything else ("/faster", "please /fast", "/fast now").
    static func parse(_ text: String) -> Command? {
        let tokens = text.lowercased().split(whereSeparator: { $0.isWhitespace })
        guard tokens.first == "/fast" else { return nil }
        switch tokens.count {
        case 1:
            return .toggle
        case 2 where tokens[1] == "on":
            return .on
        case 2 where tokens[1] == "off":
            return .off
        default:
            return nil
        }
    }

    /// The command to run for text typed in a chat, or nil when the text is
    /// not a fast-mode command or the chat's agent does not run on Claude
    /// Code (the text is then sent as usual).
    static func command(for text: String, harness: HarnessSelection?) -> Command? {
        guard case .resolved(let runtime)? = harness, runtime.kind == .claudeCode else { return nil }
        return parse(text)
    }

    /// What the composer chip runs when clicked: the `/fast off` command.
    static let chipOffCommandText = "/fast off"

    /// Whether the composer chip and sidebar badge show: the chat's agent
    /// runs on Claude Code and fast mode is on for the chat.
    static func showsIndicator(harness: HarnessSelection?, enabled: Bool) -> Bool {
        guard enabled, case .resolved(let runtime)? = harness else { return false }
        return runtime.kind == .claudeCode
    }

    /// One line for the Claude Code session's appended system prompt while
    /// fast mode is on, so the model can answer "is fast mode on?". Nothing
    /// when it is off.
    static func systemPromptNote(enabled: Bool) -> String? {
        enabled
            ? "Fast mode is on for this chat (Osaurus /fast); it bills to Claude usage credits. Tell the user if asked."
            : nil
    }

    /// The Claude Code stream's notification for running out of usage credits
    /// while fast mode is on, a `system` frame with subtype `notification`
    /// carrying "Fast mode disabled · Out of usage credits". The docs name
    /// the text, not the field that holds it, so every top-level string is
    /// checked.
    static func isOutOfCreditsNotification(_ root: [String: Any]) -> Bool {
        guard (root["type"] as? String) == "system", (root["subtype"] as? String) == "notification" else {
            return false
        }
        return root.values.contains { value in
            guard let text = (value as? String)?.lowercased() else { return false }
            return text.contains("fast mode") && text.contains("out of usage credits")
        }
    }

    /// The transcript row when fast mode turns itself off for lack of credits.
    static func creditsUnavailableNotice() -> String {
        L("Fast mode is unavailable: usage credits are off. Fast mode was turned off for this chat.")
    }

    static func resolve(_ command: Command, current: Bool) -> Bool {
        switch command {
        case .toggle: return !current
        case .on: return true
        case .off: return false
        }
    }

    /// How much conversation a switch re-bills, estimated locally.
    struct HistorySize: Equatable, Sendable {
        var messages: Int
        var approximateTokens: Int

        var isEmpty: Bool { messages == 0 }
    }

    /// The transcript rows for a `/fast` command, in order. Turning fast
    /// mode on in a chat with history leads with the re-billing warning,
    /// every time; the usage-credits note shows the first time only.
    static func notices(
        enabled: Bool,
        changed: Bool,
        firstEnable: Bool,
        history: HistorySize
    ) -> [String] {
        guard changed else {
            return [enabled ? L("Fast mode is already ON ↯") : L("Fast mode is already OFF")]
        }
        guard enabled else {
            var notices = [L("Fast mode OFF")]
            if !history.isEmpty {
                notices.append(
                    L(
                        "Standard speed keeps its own cache too, so the conversation so far is billed once more at normal prices on your next message."
                    )
                )
            }
            return notices
        }
        var notices: [String] = []
        if !history.isEmpty {
            notices.append(
                String(
                    format: L(
                        "Warning: fast mode keeps its own cache, so the whole conversation so far (%@) is re-processed and billed again at fast-mode prices (usage credits only). In a long chat this can cost a lot. Consider clearing the chat's context (start a new chat or /clear) before turning fast mode on."
                    ),
                    sizeHint(history)
                )
            )
        }
        notices.append(L("Fast mode ON ↯"))
        if firstEnable {
            notices.append(
                L(
                    "Fast mode bills to usage credits only and is up to 2.5x faster at a higher price. Switching mid-chat re-bills the conversation cache."
                )
            )
        }
        return notices
    }

    /// "about 12 messages, ~8,400 tokens".
    static func sizeHint(_ history: HistorySize) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        let count = history.approximateTokens
        let tokens = formatter.string(from: NSNumber(value: count)) ?? "\(count)"
        let messages = history.messages == 1 ? L("1 message") : String(format: L("%d messages"), history.messages)
        return String(format: L("about %@, ~%@ tokens"), messages, tokens)
    }

    // MARK: - Launch arguments

    struct SettingsMerge: Equatable {
        var arguments: [String]
        /// Merged settings to write to a private file whose path replaces the
        /// user's `--settings` file in `arguments` (see `pathPlaceholder`).
        var privateSettingsJSON: String?
        /// False when the user's own `--settings` could not be read, so it
        /// was left as it was and fast mode was not added.
        var applied: Bool
    }

    /// Stands in for the private settings file's path until the adapter
    /// writes it.
    static let pathPlaceholder = "{osaurus_fast_mode_settings}"

    /// `arguments` with `"fastMode": true` merged into the last `--settings`
    /// (inline JSON or a JSON file), or a new `--settings` when there is
    /// none. Every other setting the user passed is kept.
    static func mergingSettings(
        into arguments: [String],
        readFile: (String) -> Data? = { FileManager.default.contents(atPath: $0) }
    ) -> SettingsMerge {
        guard let location = lastSettingsValue(in: arguments) else {
            return SettingsMerge(
                arguments: arguments + ["--settings", inlineJSON([settingsKey: true]) ?? "{\"fastMode\":true}"],
                privateSettingsJSON: nil,
                applied: true
            )
        }
        let value = location.value.trimmingCharacters(in: .whitespacesAndNewlines)
        let isInline = value.hasPrefix("{")
        let data = isInline ? Data(value.utf8) : readFile((value as NSString).expandingTildeInPath)
        guard let data,
            var settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            return SettingsMerge(arguments: arguments, privateSettingsJSON: nil, applied: false)
        }
        settings[settingsKey] = true
        guard let merged = inlineJSON(settings) else {
            return SettingsMerge(arguments: arguments, privateSettingsJSON: nil, applied: false)
        }
        // A settings file can hold secrets (`apiKeyHelper`); argv is visible
        // to every process, so a merged file goes to a private file instead.
        let replacement = isInline ? merged : pathPlaceholder
        var result = arguments
        if location.isJoined {
            result[location.index] = "--settings=\(replacement)"
        } else {
            result[location.index] = replacement
        }
        return SettingsMerge(arguments: result, privateSettingsJSON: isInline ? nil : merged, applied: true)
    }

    /// Where the last `--settings` value sits: its own argument after the
    /// flag, or joined as `--settings=<value>`.
    private static func lastSettingsValue(in arguments: [String]) -> (index: Int, value: String, isJoined: Bool)? {
        for index in arguments.indices.reversed() {
            let argument = arguments[index]
            if argument.hasPrefix("--settings=") {
                return (index, String(argument.dropFirst("--settings=".count)), true)
            }
            if argument == "--settings", index + 1 < arguments.count {
                return (index + 1, arguments[index + 1], false)
            }
        }
        return nil
    }

    private static func inlineJSON(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
