//
//  HarnessTestSupport.swift
//  osaurusTests
//

import Foundation

@testable import OsaurusCore

enum HarnessFixtures {
    static func temporaryDirectory(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return URL(fileURLWithPath: realPath(dir.path), isDirectory: true)
    }

    /// `/var/…` → `/private/var/…`, matching what a child's `pwd -P` reports.
    /// (`resolvingSymlinksInPath` goes the other way.)
    static func realPath(_ path: String) -> String {
        path.withCString { pointer -> String? in
            guard let real = realpath(pointer, nil) else { return nil }
            defer { free(real) }
            return String(cString: real)
        } ?? path
    }

    @discardableResult
    static func writeExecutable(_ contents: String, named name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name, isDirectory: false)
        try Data(contents.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    static func context(
        runtime: HarnessRuntime,
        chatId: UUID = UUID(),
        agentId: UUID = UUID(),
        workingDirectory: URL,
        isUserFolder: Bool = true,
        systemPrompt: String? = nil,
        claudeCode: ClaudeCodeAgentConfig = .default,
        osaurusCLIPath: String? = nil,
        apiBase: String? = nil,
        serverReachable: Bool = false,
        sessionMode: HarnessLaunchContext.SessionMode = .automatic,
        claudeCodeFeatures: ClaudeCodeCLIFeatures = .none
    ) -> HarnessLaunchContext {
        var context = HarnessLaunchContext(
            runtime: runtime,
            chatId: chatId,
            agentId: agentId,
            agentName: "Test Agent",
            workingDirectory: workingDirectory,
            isUserFolder: isUserFolder,
            systemPrompt: systemPrompt,
            claudeCode: claudeCode,
            osaurusCLIPath: osaurusCLIPath,
            apiBase: apiBase,
            serverReachable: serverReachable,
            sessionMode: sessionMode
        )
        context.claudeCodeFeatures = claudeCodeFeatures
        return context
    }

    static func collect(_ stream: AsyncThrowingStream<HarnessEvent, Error>) async throws -> [HarnessEvent] {
        var events: [HarnessEvent] = []
        for try await event in stream { events.append(event) }
        return events
    }

    static func decodeAll(_ codec: HarnessCodec, _ lines: [String]) -> (events: [HarnessEvent], replies: [Data]) {
        var events: [HarnessEvent] = []
        var replies: [Data] = []
        for line in lines {
            let decoded = codec.decode(line: Data(line.utf8))
            events += decoded.events
            replies += decoded.replies
        }
        return (events, replies)
    }

    static func json(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// Whether a pid still names a live process.
    static func isAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0
    }

    /// A shell script that speaks enough of Pi's RPC protocol to drive a real
    /// `HarnessSession`. The message text picks the behavior:
    /// `crash` exits mid-turn, `hang` streams then waits for `abort`, `ask`
    /// raises a confirm dialog, `env` reports the launch contract, anything
    /// else answers `turn<N> pid=<pid>`. `get_state` reports `$FAKE_MODEL`
    /// (JSON; default: Pi's "unknown" model). On stdin EOF it writes "eof" to
    /// `$FAKE_EXIT_MARKER` and exits, unless `$FAKE_IGNORE_EOF` is set.
    static let fakePiScript = #"""
        #!/bin/sh
        turn=0
        if [ -n "$FAKE_MODEL" ]; then model=$FAKE_MODEL; else model='{"id":"unknown","provider":"unknown"}'; fi
        delta() {
          printf '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"%s"}}\n' "$1"
        }
        while IFS= read -r line; do
          id=$(printf '%s' "$line" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
          case "$line" in
            *'"type":"prompt"'*)
              turn=$((turn+1))
              printf '{"type":"response","command":"prompt","success":true,"id":"%s"}\n' "$id"
              printf '{"type":"agent_start"}\n'
              case "$line" in
                *'"message":"crash'*)
                  printf 'fake harness crashed\n' >&2
                  exit 3 ;;
                *'"message":"hang'*)
                  delta "working" ;;
                *'"message":"ask'*)
                  printf '{"type":"extension_ui_request","id":"d1","method":"confirm","title":"Proceed?","message":"Really?"}\n' ;;
                *'"message":"env'*)
                  delta "chat=$OSAURUS_CHAT_ID agent=$OSAURUS_AGENT_ID cwd=$(pwd -P) wd=$OSAURUS_WORKING_DIRECTORY token=$OSAURUS_AGENT_TOKEN grant=$OSAURUS_MCP_BRIDGE_GRANT args=$*"
                  printf '{"type":"agent_settled"}\n' ;;
                *)
                  delta "turn$turn pid=$$"
                  printf '{"type":"agent_settled"}\n' ;;
              esac ;;
            *'"type":"get_state"'*)
              printf '{"id":"%s","type":"response","command":"get_state","success":true,"data":{"model":%s,"isStreaming":false}}\n' "$id" "$model" ;;
            *'"type":"abort"'*)
              printf '{"type":"message_end","message":{"role":"assistant","stopReason":"aborted"}}\n'
              printf '{"type":"agent_settled"}\n' ;;
            *'"type":"extension_ui_response"'*)
              case "$line" in
                *'"confirmed":true'*) answer=yes ;;
                *) answer=no ;;
              esac
              delta "confirmed=$answer"
              printf '{"type":"agent_settled"}\n' ;;
          esac
        done
        if [ -n "$FAKE_IGNORE_EOF" ]; then
          exec sleep 600
        fi
        [ -n "$FAKE_EXIT_MARKER" ] && printf eof > "$FAKE_EXIT_MARKER"
        exit 0
        """#
}

extension Array where Element == HarnessEvent {
    var visibleText: String {
        compactMap { if case .text(let text) = $0 { return text } else { return nil } }.joined()
    }
}

/// A stand-in for `claude` whose output the test writes: every stdin line is
/// kept in `in.<n>`, and whatever the test appends to `out.<n>` is printed,
/// for the n-th process started.
struct ScriptedClaude {
    let directory: URL
    private let agentId = UUID()
    let runtime: HarnessRuntime

    /// `exitDelay`: how many seconds the process takes to end when asked to.
    init(exitDelay: Double = 0) throws {
        directory = try HarnessFixtures.temporaryDirectory("scripted-claude")
        let script = #"""
            #!/bin/sh
            case " $* " in *" --print "*) ;; *) exit 0 ;; esac
            n=1
            while [ -f "$FAKE_DIR/in.$n" ]; do n=$((n+1)); done
            touch "$FAKE_DIR/in.$n" "$FAKE_DIR/out.$n"
            printf '%s\n' "$*" > "$FAKE_DIR/args.$n"
            (
              seen=0
              while kill -0 $$ 2>/dev/null; do
                total=$(wc -l < "$FAKE_DIR/out.$n")
                if [ "$total" -gt "$seen" ]; then
                  sed -n "$((seen+1)),${total}p" "$FAKE_DIR/out.$n"
                  seen=$((total))
                  if grep -q '^__EXIT__$' "$FAKE_DIR/out.$n"; then
                    cat "$FAKE_DIR/err.$n" >&2 2>/dev/null
                    kill -9 $$
                  fi
                fi
                sleep 0.02
              done
            ) &
            while IFS= read -r line; do printf '%s\n' "$line" >> "$FAKE_DIR/in.$n"; done
            sleep $FAKE_EXIT_DELAY
            """#
        let executable = try HarnessFixtures.writeExecutable(script, named: "claude", in: directory)
        runtime = HarnessRuntime(
            name: "Fake Claude",
            kind: .claudeCode,
            executable: executable.path,
            environment: [
                "FAKE_DIR": directory.path, "CLAUDE_CONFIG_DIR": directory.path, "FAKE_EXIT_DELAY": "\(exitDelay)",
            ]
        )
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func context(chatId: UUID, systemPrompt: String? = nil) -> HarnessLaunchContext {
        HarnessFixtures.context(
            runtime: runtime,
            chatId: chatId,
            agentId: agentId,
            workingDirectory: directory,
            systemPrompt: systemPrompt,
            sessionMode: .forceNew
        )
    }

    func emit(_ lines: String..., process: Int = 1) throws {
        let handle = try FileHandle(forWritingTo: directory.appendingPathComponent("out.\(process)"))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    /// Ends the process with an error, as the CLI does for a bad session id.
    func fail(_ message: String, process: Int = 1) throws {
        try Data(message.utf8).write(to: directory.appendingPathComponent("err.\(process)"))
        try emit(Self.exit, process: process)
    }

    /// What the process read on stdin so far.
    func received(process: Int = 1) -> [[String: Any]] {
        let url = directory.appendingPathComponent("in.\(process)")
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map { HarnessFixtures.json(Data($0.utf8)) }
    }

    func messageIds(process: Int = 1) -> [String] {
        received(process: process).filter { $0["type"] as? String == "user" }.map { $0["uuid"] as? String ?? "" }
    }

    /// Waits for the n-th user message and returns its uuid.
    func message(_ n: Int = 1, process: Int = 1) async throws -> String {
        for _ in 0 ..< 400 {
            let ids = messageIds(process: process)
            if ids.count >= n { return ids[n - 1] }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw HarnessError.launchFailed(runtime: "Fake Claude", detail: "message \(n) never arrived")
    }

    /// The text blocks of the n-th user message.
    func texts(_ n: Int = 1, process: Int = 1) async throws -> [String] {
        _ = try await message(n, process: process)
        let record = received(process: process).filter { $0["type"] as? String == "user" }[n - 1]
        let content = (record["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        return content.compactMap { $0["text"] as? String }
    }

    func arguments(process: Int = 1) -> String {
        (try? String(contentsOf: directory.appendingPathComponent("args.\(process)"), encoding: .utf8)) ?? ""
    }

    /// The file Claude Code keeps a session in.
    func writeSessionFile(_ id: UUID, _ contents: String = "") throws {
        let project = directory.appendingPathComponent("projects/p", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: project.appendingPathComponent("\(id.uuidString.lowercased()).jsonl"))
    }

    func removeSessionFiles() throws {
        try FileManager.default.removeItem(at: directory.appendingPathComponent("projects"))
    }

    // MARK: Frames, as CLI 2.1.356 writes them

    static let initFrame =
        #"{"type":"system","subtype":"init","session_id":"s","model":"claude-haiku-4-5","claude_code_version":"2.1.356"}"#
    /// From a version that doesn't name the messages it takes.
    static let oldInitFrame =
        #"{"type":"system","subtype":"init","session_id":"s","model":"claude-haiku-4-5","claude_code_version":"2.1.250"}"#
    /// Not a frame: kills the process.
    static let exit = "__EXIT__"
    static let taskEnded =
        #"{"type":"system","subtype":"task_notification","task_id":"b1","status":"completed","output_file":"f","summary":"ok"}"#
    /// A finished shell task's origin, and a finished subagent's.
    static let taskOrigin = #"{"kind":"task-notification","producer":"session-task","runId":"r1"}"#
    static let subagentOrigin = #"{"kind":"peer","from":"a1","senderTaskId":"a1","handback":true}"#

    static func text(_ text: String) -> String {
        #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":""#
            + text + #""}},"parent_tool_use_id":null}"#
    }

    /// Text on a frame that names the message it answers.
    static func reply(_ text: String, to id: String) -> String {
        self.text(text).dropLast() + #","user_message_uuid":"\#(id)","user_message_uuids":["\#(id)"]}"#
    }

    static func result(
        _ ids: [String] = [],
        origin: String? = nil,
        turns: Int = 1,
        error: String? = nil
    ) -> String {
        var fields = [#""type":"result","num_turns":\#(turns),"usage":{"output_tokens":1}"#]
        if let error {
            fields.append(#""subtype":"error_during_execution","is_error":true,"result":"\#(error)""#)
        } else {
            fields.append(#""subtype":"success","is_error":false,"result":"""#)
        }
        if let origin { fields.append(#""origin":\#(origin)"#) }
        if let last = ids.last {
            let list = ids.map { "\"\($0)\"" }.joined(separator: ",")
            fields.append(#""user_message_uuid":"\#(last)","user_message_uuids":[\#(list)]"#)
        }
        return "{" + fields.joined(separator: ",") + "}"
    }
}
