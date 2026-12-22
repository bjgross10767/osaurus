//
//  HarnessContextUsage.swift
//  osaurus
//
//  How full a harness chat's context is, as the harness itself reports it.
//  Claude Code keeps its own context (system prompt, tools, history,
//  compaction), so Osaurus's local token estimate says nothing about it; the
//  numbers here come from Claude Code's own usage report.
//

import Foundation

/// One context reading from Claude Code.
///
/// `usedTokens` is the last main-loop API call's prompt size:
/// `input_tokens + cache_creation_input_tokens + cache_read_input_tokens`.
/// That is the same sum Claude Code's status line calls the tokens
/// "currently in the context window". The call's output tokens are not
/// included; they become input on the next call.
public struct HarnessContextUsage: Codable, Sendable, Equatable {
    public var usedTokens: Int
    public var inputTokens: Int
    public var cacheReadTokens: Int
    public var cacheCreationTokens: Int
    /// The model's context window, or nil when unknown.
    public var contextWindow: Int?
    /// True when `contextWindow` is guessed from the model id rather than
    /// reported by Claude Code (`modelUsage.contextWindow`).
    public var windowIsEstimated: Bool
    /// The model id Claude Code reported for the call.
    public var model: String?

    public init(
        usedTokens: Int,
        inputTokens: Int = 0,
        cacheReadTokens: Int = 0,
        cacheCreationTokens: Int = 0,
        contextWindow: Int? = nil,
        windowIsEstimated: Bool = false,
        model: String? = nil
    ) {
        self.usedTokens = usedTokens
        self.inputTokens = inputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.contextWindow = contextWindow
        self.windowIsEstimated = windowIsEstimated
        self.model = model
    }

    /// The composer chip's amber threshold, the same 85% the native chip
    /// uses.
    public static let nearLimitThreshold: Double = 0.85

    /// Fraction of the window in use, or nil when the window is unknown.
    public var usageRatio: Double? {
        guard let contextWindow, contextWindow > 0 else { return nil }
        return Double(max(0, usedTokens)) / Double(contextWindow)
    }

    public var isNearLimit: Bool { (usageRatio ?? 0) >= Self.nearLimitThreshold }

    /// A context window guessed from a Claude model id, for when the stream
    /// has not reported one yet. Follows Claude Code's model configuration
    /// docs: a `[1m]` variant, Fable, Sonnet 5 and later, Haiku 5.5 and
    /// later, and Opus 4.7 and later run with a 1M window; other Claude
    /// models run with 200K. Anything else is unknown.
    public static func estimatedContextWindow(model: String?) -> Int? {
        guard let raw = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty
        else { return nil }
        let million = 1_000_000
        let standard = 200_000
        if raw.hasSuffix("[1m]") { return million }
        // Aliases resolve to the current models, which all have 1M windows.
        if ["opus", "sonnet", "haiku", "fable", "best"].contains(raw) { return million }

        let parts = raw.split(separator: "-").map(String.init)
        guard let familyIndex = parts.firstIndex(where: { ["opus", "sonnet", "haiku", "fable"].contains($0) }),
            raw.contains("claude")
        else { return nil }
        let family = parts[familyIndex]
        if family == "fable" { return million }
        // Version numbers follow the family name: `opus-4-7`, `sonnet-5`.
        // A dated suffix (`-20250929`) is not a minor version.
        let numbers = parts[(familyIndex + 1)...].prefix(2).compactMap { part -> Int? in
            guard let value = Int(part), value < 100 else { return nil }
            return value
        }
        guard let major = numbers.first else { return standard }
        let minor = numbers.count > 1 ? numbers[1] : 0
        switch family {
        case "sonnet": return major >= 5 ? million : standard
        case "haiku": return (major, minor) >= (5, 5) ? million : standard
        case "opus": return (major, minor) >= (4, 7) ? million : standard
        default: return standard
        }
    }
}

/// A reading plus when Osaurus received it, as persisted per chat.
public struct HarnessContextUsageRecord: Codable, Sendable, Equatable {
    public var usage: HarnessContextUsage
    public var updatedAt: Date

    public init(usage: HarnessContextUsage, updatedAt: Date) {
        self.usage = usage
        self.updatedAt = updatedAt
    }

    /// Fold a new reading into the previous one. A reading without a
    /// reported window (the first call after a relaunch, before its `result`
    /// arrives) keeps the window Claude Code reported earlier for the same
    /// model rather than falling back to a guess.
    public static func merged(
        previous: HarnessContextUsageRecord?,
        reading: HarnessContextUsage,
        at date: Date
    ) -> HarnessContextUsageRecord {
        var usage = reading
        if usage.contextWindow == nil || usage.windowIsEstimated,
            let previous, !previous.usage.windowIsEstimated,
            let window = previous.usage.contextWindow,
            usage.model == nil || previous.usage.model == nil || usage.model == previous.usage.model
        {
            usage.contextWindow = window
            usage.windowIsEstimated = false
        }
        if usage.model == nil { usage.model = previous?.usage.model }
        return HarnessContextUsageRecord(usage: usage, updatedAt: date)
    }
}
