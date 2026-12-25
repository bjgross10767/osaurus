// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

/// The phone's queue with a chat that runs on Claude Code: a stand-in for the
/// CLI that speaks its stream-json, through the real harness code.
@MainActor
@Suite("ChatMessages with Claude Code", .serialized)
struct ChatMessagesClaudeCodeTests {
    /// Answers every message, except one with "hold": that turn writes
    /// "working", starts a tool and goes on until it is interrupted.
    private static let fakeCLI = #"""
        #!/bin/sh
        case "$1" in --version) echo "2.1.356 (Claude Code)"; exit 0 ;; --help) exit 0 ;; esac
        delta() {
          printf '{"type":"stream_event","event":{"type":"content_block_delta","index":0,'
          printf '"delta":{"type":"text_delta","text":"%s"}}}\n' "$1"
        }
        echo '{"type":"system","subtype":"init","session_id":"s","tools":[]}'
        while IFS= read -r line; do
          case "$line" in
            *'"subtype":"interrupt"'*)
              echo '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"","duration_ms":5}' ;;
            *hold*)
              delta working
              printf '{"type":"stream_event","event":{"type":"content_block_start","index":1,'
              printf '"content_block":{"type":"tool_use","id":"toolu_01","name":"Bash","input":{}}}}\n' ;;
            *)
              delta answered
              echo '{"type":"result","subtype":"success","is_error":false,"duration_ms":5,"result":"answered"}' ;;
          esac
        done
        """#

    private func withClaudeCode(_ body: @MainActor @Sendable @escaping (PhoneChat) async throws -> Void) async throws {
        try await PhoneChat.run {
            let directory = try HarnessFixtures.temporaryDirectory("chat-messages")
            let script = try HarnessFixtures.writeExecutable(Self.fakeCLI, named: "claude", in: directory)
            let runtime = HarnessRuntime(name: "Fake Claude", kind: .claudeCode, executable: script.path)
            HarnessRuntimeStore.shared.upsert(runtime)
            var agent = Agent(name: "Coder", autonomousExec: AutonomousExecConfig(enabled: false))
            agent.runtime = .harness(runtime.id)
            AgentManager.shared.add(agent)
            let chat = PhoneChat(agent: agent.id, answers: true)
            let result: Result<Void, any Error>
            do { result = .success(try await body(chat)) } catch { result = .failure(error) }
            chat.session.stop()
            await HarnessSessionManager.shared.close(chatId: chat.id)
            _ = await AgentManager.shared.delete(id: agent.id)
            HarnessRuntimeStore.shared.remove(id: runtime.id)
            try? FileManager.default.removeItem(at: directory)
            try result.get()
        }
    }

    @Test("messages queue during a turn; an interrupt keeps its text and sends them together")
    func queueAndInterrupt() async throws {
        try await withClaudeCode { chat in
            let (first, second, third) = (UUID(), UUID(), UUID())
            let answer = try await chat.post(first, "hold on")
            #expect(answer.object["status"] as? String == "queued")
            #expect(answer.object["queue_reason"] as? String == "starting")
            try await waitUntil(timeout: .seconds(30)) {
                chat.session.turns.last { $0.role == .assistant }?.content == "working"
            }
            #expect(chat.status(first) == .running)
            let queued = try await chat.post(second, "next one")
            #expect(queued.object["queue_reason"] as? String == "busy")
            let reply = try #require(ChatReplies.current(in: chat.id)?.id)
            let now = try await chat.post(third, "right now", ["interrupt": ["reply_id": reply.uuidString]])
            #expect(now.status == 202 && now.object["interrupted"] as? Bool == true)
            try await waitUntil(timeout: .seconds(30)) { chat.status(third) == .done }
            try await chat.settled()
            #expect(chat.sent == ["hold on", "next one\n\nright now"])
            #expect(await chat.message(first)?["reason"] as? String == "stopped")
            #expect(await chat.message(second)?["turn_id"] as? String == queued.messageId)
            let said = chat.session.turns.filter { $0.role == .assistant }.map(\.content)
            #expect(said == ["hi", "working", "answered"])
        }
    }

    @Test("what a Claude Code chat or an internal agent's chat can't take is refused")
    func refusals() async throws {
        try await withClaudeCode { chat in
            for field in ["model", "reasoning"] {
                let refused = try await chat.post(UUID(), "hi", [field: "x"])
                #expect(refused.status == 400 && refused.code == "not_supported_for_coder")
            }
            #expect(try await chat.post(UUID(), "/fast on").code == "local_command")
            let architect = PhoneChat(agent: Agent.architectId)
            let refused = try await architect.post(UUID(), "hi")
            #expect(refused.status == 403 && refused.code == "built_in_agent_not_exposable")
        }
    }
}
