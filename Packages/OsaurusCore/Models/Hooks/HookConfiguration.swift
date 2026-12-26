//
//  HookConfiguration.swift
//  osaurus
//
//  User hooks: shell commands that run at agent lifecycle points, modeled
//  on Claude Code hooks (docs/HOOKS.md). This file holds the pure value
//  types: event names, where an event came from, the parsed
//  `~/.osaurus/config/hooks.json`, and the tool-name matcher.
//

import Foundation

/// A lifecycle point a hook can attach to. Raw values are the Claude Code
/// event names, so a `hooks.json` block copied from Claude Code settings
/// keeps working.
public enum HookEventName: String, CaseIterable, Sendable, Codable {
    case preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse"
    case postToolUseFailure = "PostToolUseFailure"
    case userPromptSubmit = "UserPromptSubmit"
    case stop = "Stop"
    case sessionStart = "SessionStart"

    /// Events whose matcher filters on a value. Claude Code silently ignores
    /// a matcher on the others, and so does Osaurus.
    var supportsMatcher: Bool {
        switch self {
        case .preToolUse, .postToolUse, .postToolUseFailure, .sessionStart: return true
        case .userPromptSubmit, .stop: return false
        }
    }

    /// Claude Code event names Osaurus does not fire yet. A `hooks.json`
    /// entry for one of them is reported as a warning, not an error.
    static let knownUnsupportedNames: Set<String> = [
        "PostToolBatch", "PermissionRequest", "PermissionDenied",
        "Notification", "SubagentStart", "SubagentStop", "SessionEnd", "PreCompact",
        "PostCompact", "StopFailure", "Interrupt", "Setup", "InstructionsLoaded",
        "UserPromptExpansion", "PreSkillShellCommand", "MessageDisplay", "TaskCreated",
        "TaskCompleted", "TeammateIdle", "ConfigChange", "CwdChanged", "DirectoryAdded",
        "FileChanged", "WorktreeCreate", "WorktreeRemove", "Elicitation", "ElicitationResult",
        "PreModelSwitch", "PostModelSwitch",
    ]
}

/// Where the event that fires a hook came from. Every hook input carries it
/// as `origin`. Native surfaces fire hooks by default; every other surface
/// fires a hook only when its entry lists the surface in `surfaces`.
public enum HookOrigin: String, CaseIterable, Sendable, Codable {
    /// An in-app Osaurus chat (and the subagents and tools it runs).
    case chat
    /// An Osaurus tool called by an attended Claude Code (or other harness)
    /// chat through the local bridge.
    case harness
    /// An HTTP API or MCP caller, including an unattended harness bridge call.
    case api
    /// A native plugin's host API.
    case plugin
    /// An inbound Agent Channel message (Telegram, Slack, email, ...).
    case channel
    /// A schedule, folder watcher, webhook, email trigger or self wake-up.
    case automation
    /// A run hosted for another device or person: a synced device, a paired
    /// phone, or a workspace teammate.
    case remote

    /// Surfaces that fire hooks without an opt-in.
    public var isNative: Bool { self == .chat || self == .harness }

    /// Pure resolution from the provenance signals a run carries. Order
    /// matters: the most specific outside surface wins.
    static func resolve(
        sessionSource: SessionSource?,
        isExternalSurface: Bool,
        isUnattendedDispatch: Bool,
        isHarnessBridgeCall: Bool,
        isRemoteHosted: Bool
    ) -> HookOrigin {
        if isRemoteHosted || sessionSource == .workspace { return .remote }
        if sessionSource == .channel { return .channel }
        if isUnattendedDispatch { return .automation }
        switch sessionSource {
        case .schedule, .watcher, .webhook, .email, .automation, .selfSchedule:
            return .automation
        default:
            break
        }
        if isHarnessBridgeCall { return isExternalSurface ? .api : .harness }
        if sessionSource == .plugin { return .plugin }
        if isExternalSurface || sessionSource == .http { return .api }
        return .chat
    }
}

/// One `{"type": "command", ...}` handler from `hooks.json`.
public struct HookCommandHandler: Sendable, Equatable {
    /// Shell command (shell form) or executable (exec form, with `args`).
    public var command: String
    /// Exec form: argument vector, no shell involved.
    public var args: [String]?
    /// Seconds before the command is stopped. `nil` uses the default.
    public var timeoutSeconds: Double?
    /// Outside surfaces this handler also runs for (`chat` and `harness`
    /// always run).
    public var surfaces: Set<HookOrigin>

    public static let defaultTimeoutSeconds: Double = 60

    public init(
        command: String,
        args: [String]? = nil,
        timeoutSeconds: Double? = nil,
        surfaces: Set<HookOrigin> = []
    ) {
        self.command = command
        self.args = args
        self.timeoutSeconds = timeoutSeconds
        self.surfaces = surfaces
    }

    var effectiveTimeoutSeconds: Double { timeoutSeconds ?? Self.defaultTimeoutSeconds }

    /// Whether this handler runs for an event from `origin`.
    func runs(for origin: HookOrigin) -> Bool {
        origin.isNative || surfaces.contains(origin)
    }
}

/// A matcher group: an optional filter plus the handlers it runs.
public struct HookMatcherGroup: Sendable, Equatable {
    public var matcher: HookMatcher
    public var handlers: [HookCommandHandler]

    public init(matcher: HookMatcher = .all, handlers: [HookCommandHandler]) {
        self.matcher = matcher
        self.handlers = handlers
    }
}

/// A problem found while reading `hooks.json`. The broken entry is skipped;
/// everything else still loads.
public struct HookConfigWarning: Sendable, Equatable, Identifiable {
    /// JSON-path-like location, e.g. `hooks.PreToolUse[0].hooks[1]`.
    public let location: String
    public let message: String

    public var id: String { location + "\u{1F}" + message }

    public init(location: String, message: String) {
        self.location = location
        self.message = message
    }
}

/// The parsed `hooks.json`.
public struct HookConfiguration: Sendable, Equatable {
    public var groups: [HookEventName: [HookMatcherGroup]]
    public var warnings: [HookConfigWarning]

    public init(groups: [HookEventName: [HookMatcherGroup]] = [:], warnings: [HookConfigWarning] = []) {
        self.groups = groups
        self.warnings = warnings
    }

    public static let empty = HookConfiguration()

    /// Number of handlers across every event.
    public var handlerCount: Int {
        groups.values.reduce(0) { $0 + $1.reduce(0) { $0 + $1.handlers.count } }
    }

    /// Handlers to run for one event, in file order, after the matcher and
    /// surface filters. A handler listed twice with the same command and
    /// arguments runs once, as in Claude Code.
    func handlers(for event: HookEventName, matching value: String?, origin: HookOrigin) -> [HookCommandHandler] {
        var seen = Set<String>()
        var result: [HookCommandHandler] = []
        for group in groups[event] ?? [] {
            if event.supportsMatcher, !group.matcher.matches(value ?? "") { continue }
            for handler in group.handlers where handler.runs(for: origin) {
                let key = handler.command + "\u{1F}" + (handler.args ?? []).joined(separator: "\u{1F}")
                if seen.insert(key).inserted { result.append(handler) }
            }
        }
        return result
    }

    // MARK: - Parsing

    /// Lenient parse: a broken entry becomes a warning and is skipped, so one
    /// typo never turns every hook off.
    public static func parse(_ data: Data) -> HookConfiguration {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            return HookConfiguration(warnings: [
                .init(location: "hooks.json", message: L("The file is not valid JSON."))
            ])
        }
        guard let object = root as? [String: Any] else {
            return HookConfiguration(warnings: [
                .init(location: "hooks.json", message: L("The file must hold a JSON object."))
            ])
        }
        guard let hooksValue = object["hooks"] else {
            return HookConfiguration(warnings: [
                .init(location: "hooks.json", message: L("There is no \"hooks\" object, so no hook runs."))
            ])
        }
        guard let hooks = hooksValue as? [String: Any] else {
            return HookConfiguration(warnings: [
                .init(location: "hooks", message: L("\"hooks\" must be an object keyed by event name."))
            ])
        }

        var config = HookConfiguration()
        for eventName in hooks.keys.sorted() {
            let location = "hooks.\(eventName)"
            guard let event = HookEventName(rawValue: eventName) else {
                let message =
                    HookEventName.knownUnsupportedNames.contains(eventName)
                    ? L("Osaurus does not fire \(eventName) yet, so these hooks never run.")
                    : L("\(eventName) is not a hook event.")
                config.warnings.append(.init(location: location, message: message))
                continue
            }
            guard let rawGroups = hooks[eventName] as? [Any] else {
                config.warnings.append(.init(location: location, message: L("Must be an array of matcher groups.")))
                continue
            }
            var groups: [HookMatcherGroup] = []
            for (index, rawGroup) in rawGroups.enumerated() {
                if let group = parseGroup(rawGroup, location: "\(location)[\(index)]", warnings: &config.warnings) {
                    groups.append(group)
                }
            }
            if !groups.isEmpty { config.groups[event] = groups }
        }
        return config
    }

    private static func parseGroup(
        _ raw: Any,
        location: String,
        warnings: inout [HookConfigWarning]
    ) -> HookMatcherGroup? {
        guard let group = raw as? [String: Any] else {
            warnings.append(.init(location: location, message: L("A matcher group must be an object.")))
            return nil
        }
        var matcher = HookMatcher.all
        if let rawMatcher = group["matcher"] {
            guard let text = rawMatcher as? String else {
                warnings.append(.init(location: location + ".matcher", message: L("\"matcher\" must be a string.")))
                return nil
            }
            guard let parsed = HookMatcher(text) else {
                warnings.append(
                    .init(location: location + ".matcher", message: L("\"\(text)\" is not a valid regular expression."))
                )
                return nil
            }
            matcher = parsed
        }
        guard let rawHandlers = group["hooks"] as? [Any] else {
            warnings.append(.init(location: location, message: L("A matcher group needs a \"hooks\" array.")))
            return nil
        }
        var handlers: [HookCommandHandler] = []
        for (index, rawHandler) in rawHandlers.enumerated() {
            if let handler = parseHandler(rawHandler, location: "\(location).hooks[\(index)]", warnings: &warnings) {
                handlers.append(handler)
            }
        }
        return handlers.isEmpty ? nil : HookMatcherGroup(matcher: matcher, handlers: handlers)
    }

    private static func parseHandler(
        _ raw: Any,
        location: String,
        warnings: inout [HookConfigWarning]
    ) -> HookCommandHandler? {
        guard let handler = raw as? [String: Any] else {
            warnings.append(.init(location: location, message: L("A hook must be an object.")))
            return nil
        }
        guard let type = handler["type"] as? String else {
            warnings.append(.init(location: location, message: L("A hook needs \"type\": \"command\".")))
            return nil
        }
        guard type == "command" else {
            warnings.append(
                .init(location: location, message: L("Hook type \"\(type)\" is not supported; only \"command\" runs."))
            )
            return nil
        }
        guard let command = handler["command"] as? String,
            !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            warnings.append(.init(location: location, message: L("A command hook needs a non-empty \"command\".")))
            return nil
        }
        if handler["if"] != nil {
            warnings.append(
                .init(
                    location: location + ".if",
                    message: L("\"if\" conditions are not supported, so this hook is skipped.")
                )
            )
            return nil
        }
        if let shell = handler["shell"] as? String, shell != "bash" {
            warnings.append(
                .init(location: location + ".shell", message: L("Shell \"\(shell)\" is not supported on macOS."))
            )
            return nil
        }
        var args: [String]?
        if let rawArgs = handler["args"] {
            guard let list = rawArgs as? [Any], list.allSatisfy({ $0 is String }) else {
                warnings.append(
                    .init(location: location + ".args", message: L("\"args\" must be an array of strings."))
                )
                return nil
            }
            args = list.compactMap { $0 as? String }
        }
        var timeout: Double?
        if let rawTimeout = handler["timeout"] {
            if let number = rawTimeout as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                number.doubleValue > 0
            {
                timeout = number.doubleValue
            } else {
                warnings.append(
                    .init(
                        location: location + ".timeout",
                        message: L("\"timeout\" must be a positive number of seconds; the default 60 is used.")
                    )
                )
            }
        }
        var surfaces = Set<HookOrigin>()
        if let rawSurfaces = handler["surfaces"] {
            if let list = rawSurfaces as? [Any] {
                for item in list {
                    if let name = item as? String, let origin = HookOrigin(rawValue: name) {
                        surfaces.insert(origin)
                    } else {
                        warnings.append(
                            .init(
                                location: location + ".surfaces",
                                message: L(
                                    "\"\(String(describing: item))\" is not a surface; use api, plugin, channel, automation or remote."
                                )
                            )
                        )
                    }
                }
            } else {
                warnings.append(
                    .init(location: location + ".surfaces", message: L("\"surfaces\" must be an array of names."))
                )
            }
        }
        if handler["async"] as? Bool == true || handler["asyncRewake"] as? Bool == true {
            warnings.append(
                .init(location: location + ".async", message: L("Background hooks are not supported; it runs in line."))
            )
        }
        if let onFailure = handler["onFailure"] as? String, onFailure == "block" {
            warnings.append(
                .init(
                    location: location + ".onFailure",
                    message: L("\"onFailure\": \"block\" is not supported; a failed hook never blocks.")
                )
            )
        }
        return HookCommandHandler(command: command, args: args, timeoutSeconds: timeout, surfaces: surfaces)
    }
}

/// The `matcher` of a group, evaluated the way Claude Code does:
/// `*`, empty or omitted matches everything; a value made only of letters,
/// digits, `_`, `-`, spaces, `,` and `|` is a list of exact names; anything
/// else is an unanchored regular expression.
public enum HookMatcher: Sendable, Equatable {
    case all
    case exact(Set<String>)
    case regex(String)

    private static let exactCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_- ,|"
    )

    /// `nil` when the value takes the regular-expression path and does not compile.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed == "*" {
            self = .all
            return
        }
        if trimmed.unicodeScalars.allSatisfy({ Self.exactCharacters.contains($0) }) {
            let names =
                trimmed
                .split(whereSeparator: { $0 == "|" || $0 == "," })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            self = .exact(Set(names))
            return
        }
        guard (try? NSRegularExpression(pattern: text)) != nil else { return nil }
        self = .regex(text)
    }

    public func matches(_ value: String) -> Bool {
        switch self {
        case .all:
            return true
        case .exact(let names):
            return names.contains(value)
        case .regex(let pattern):
            guard let expression = try? NSRegularExpression(pattern: pattern) else { return false }
            let range = NSRange(value.startIndex..., in: value)
            return expression.firstMatch(in: value, range: range) != nil
        }
    }
}
