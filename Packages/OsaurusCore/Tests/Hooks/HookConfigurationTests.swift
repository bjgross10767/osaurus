//
//  HookConfigurationTests.swift
//  osaurusTests
//
//  hooks.json parsing (valid files and broken entries), the Claude Code
//  matcher rules, and which handlers run for which surface.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Hook configuration")
struct HookConfigurationTests {
    private func parse(_ json: String) -> HookConfiguration {
        HookConfiguration.parse(Data(json.utf8))
    }

    @Test func parsesClaudeCodeShape() throws {
        let config = parse(
            """
            {"hooks": {
              "PreToolUse": [{"matcher": "file_write|file_edit",
                              "hooks": [{"type": "command", "command": "./check.sh", "timeout": 5}]}],
              "Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]
            }}
            """
        )
        #expect(config.warnings.isEmpty)
        #expect(config.handlerCount == 2)
        let pre = try #require(config.groups[.preToolUse]?.first)
        #expect(pre.matcher == .exact(["file_write", "file_edit"]))
        #expect(pre.handlers.first?.timeoutSeconds == 5)
        #expect(config.groups[.stop]?.first?.handlers.first?.effectiveTimeoutSeconds == 60)
    }

    @Test func brokenEntriesBecomeWarningsAndTheRestLoads() {
        let config = parse(
            """
            {"hooks": {
              "PreToolUse": [
                {"matcher": "[", "hooks": [{"type": "command", "command": "a"}]},
                {"hooks": [{"type": "http", "url": "http://x"}]},
                {"hooks": [{"type": "command"}]},
                {"hooks": [{"type": "command", "command": "b", "if": "Bash(rm *)"}]},
                {"hooks": [{"type": "command", "command": "c", "timeout": -1, "surfaces": ["api", "moon"]}]},
                "nope"
              ],
              "Notification": [{"hooks": [{"type": "command", "command": "d"}]}],
              "Bogus": []
            }}
            """
        )
        #expect(config.handlerCount == 1)
        let kept = config.groups[.preToolUse]?.first?.handlers.first
        #expect(kept?.command == "c")
        #expect(kept?.timeoutSeconds == nil)
        #expect(kept?.surfaces == [.api])
        let locations = config.warnings.map(\.location)
        #expect(locations.contains("hooks.PreToolUse[0].matcher"))
        #expect(locations.contains("hooks.PreToolUse[1].hooks[0]"))
        #expect(locations.contains("hooks.PreToolUse[2].hooks[0]"))
        #expect(locations.contains("hooks.PreToolUse[3].hooks[0].if"))
        #expect(locations.contains("hooks.PreToolUse[4].hooks[0].timeout"))
        #expect(locations.contains("hooks.PreToolUse[4].hooks[0].surfaces"))
        #expect(locations.contains("hooks.PreToolUse[5]"))
        #expect(locations.contains("hooks.Notification"))
        #expect(locations.contains("hooks.Bogus"))
    }

    @Test func wholeFileProblemsAreWarnings() {
        #expect(parse("not json").warnings.count == 1)
        #expect(parse("[]").warnings.count == 1)
        #expect(parse("{}").warnings.count == 1)
        #expect(parse(#"{"hooks": []}"#).warnings.count == 1)
        #expect(parse(#"{"hooks": {}}"#).warnings.isEmpty)
    }

    @Test func matcherFollowsClaudeCodeRules() throws {
        #expect(HookMatcher("") == .all)
        #expect(HookMatcher("*") == .all)
        #expect(try #require(HookMatcher("file_write")).matches("file_write"))
        #expect(try #require(HookMatcher("file_write")).matches("file_write_all") == false)
        let list = try #require(HookMatcher("file_write, shell_run | git_commit"))
        #expect(list.matches("shell_run") && list.matches("git_commit") && !list.matches("file_read"))
        let regex = try #require(HookMatcher("^mcp_.*"))
        #expect(regex.matches("mcp_github_search") && !regex.matches("x_mcp_y"))
        // Regex path is unanchored, as in Claude Code.
        #expect(try #require(HookMatcher("edit.*")).matches("file_edit"))
        #expect(HookMatcher("(") == nil)
    }

    @Test func matcherIsIgnoredOnEventsWithoutMatcherSupport() {
        let config = parse(
            #"{"hooks": {"Stop": [{"matcher": "nothing_matches", "hooks": [{"type": "command", "command": "x"}]}]}}"#
        )
        #expect(config.handlers(for: .stop, matching: nil, origin: .chat).count == 1)
    }

    @Test func outsideSurfacesNeedAnOptIn() {
        let config = parse(
            """
            {"hooks": {"PreToolUse": [{"hooks": [
              {"type": "command", "command": "native-only"},
              {"type": "command", "command": "api-too", "surfaces": ["api"]}
            ]}]}}
            """
        )
        let commands = { (origin: HookOrigin) in
            config.handlers(for: .preToolUse, matching: "t", origin: origin).map(\.command)
        }
        #expect(commands(.chat) == ["native-only", "api-too"])
        #expect(commands(.harness) == ["native-only", "api-too"])
        #expect(commands(.api) == ["api-too"])
        #expect(commands(.channel).isEmpty)
        #expect(commands(.automation).isEmpty)
        #expect(commands(.remote).isEmpty)
    }

    @Test func duplicateHandlersRunOnce() {
        let config = parse(
            """
            {"hooks": {"PreToolUse": [
              {"hooks": [{"type": "command", "command": "same"}]},
              {"matcher": "t", "hooks": [{"type": "command", "command": "same"}]}
            ]}}
            """
        )
        #expect(config.handlers(for: .preToolUse, matching: "t", origin: .chat).count == 1)
    }

    @Test func originResolution() {
        func resolve(
            _ source: SessionSource?,
            external: Bool = false,
            unattended: Bool = false,
            harness: Bool = false,
            remote: Bool = false
        ) -> HookOrigin {
            HookOrigin.resolve(
                sessionSource: source,
                isExternalSurface: external,
                isUnattendedDispatch: unattended,
                isHarnessBridgeCall: harness,
                isRemoteHosted: remote
            )
        }
        #expect(resolve(.chat) == .chat)
        #expect(resolve(nil) == .chat)
        #expect(resolve(.chat, harness: true) == .harness)
        #expect(resolve(nil, external: true, harness: true) == .api)
        #expect(resolve(.http) == .api)
        #expect(resolve(nil, external: true) == .api)
        #expect(resolve(.plugin) == .plugin)
        #expect(resolve(.channel, external: true) == .channel)
        #expect(resolve(.schedule) == .automation)
        #expect(resolve(.chat, unattended: true) == .automation)
        #expect(resolve(.workspace) == .remote)
        #expect(resolve(.chat, remote: true) == .remote)
    }
}
