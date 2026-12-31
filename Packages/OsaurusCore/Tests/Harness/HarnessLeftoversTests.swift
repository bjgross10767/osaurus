//
//  HarnessLeftoversTests.swift
//  osaurusTests
//
//  Which processes `HarnessLeftovers` ends: a recorded one whose Osaurus is
//  gone, with its descendants, and nothing else. A shell script stands in for
//  the harness.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Harness leftovers", .serialized)
struct HarnessLeftoversTests {

    /// `$1` "stubborn" ignores SIGTERM. The sleep is a descendant.
    private static let dummy = #"""
        #!/bin/sh
        [ "$1" = stubborn ] && trap '' TERM
        sleep 300 &
        echo $! > "$0.child.$$"
        while :; do wait; sleep 1; done
        """#

    private final class Fixture {
        let directory: URL
        let script: URL
        let leftovers: HarnessLeftovers
        let file: URL
        private var pids: [Int32] = []

        init() throws {
            directory = try HarnessFixtures.temporaryDirectory("harness-leftovers")
            script = try HarnessFixtures.writeExecutable(HarnessLeftoversTests.dummy, named: "dummy", in: directory)
            file = directory.appendingPathComponent("processes.json")
            leftovers = HarnessLeftovers(file: file, termGrace: 0.5)
        }

        /// Starts the script and waits for its child. With `orphan`, the
        /// shell that started it has ended, so launchd is its parent.
        func start(_ arguments: [String], orphan: Bool = true) async throws -> (pid: Int32, child: Int32) {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            let launch = orphan ? #""$0" "$@" >/dev/null 2>&1 & echo $!"# : #"echo $$; exec "$0" "$@" >/dev/null 2>&1"#
            process.arguments = ["-c", launch, script.path] + arguments
            process.standardOutput = output
            try process.run()
            let line = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let pid = try #require(Int32(line.trimmingCharacters(in: .whitespacesAndNewlines)))
            pids.append(pid)
            let note = "\(script.path).child.\(pid)"
            for _ in 0 ..< 200 {
                if let text = try? String(contentsOfFile: note, encoding: .utf8),
                    let child = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
                {
                    pids.append(child)
                    return (pid, child)
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            throw CocoaError(.fileReadNoSuchFile)
        }

        func write(_ entries: [HarnessLeftovers.Entry]) throws {
            try JSONEncoder().encode(entries).write(to: file)
        }

        deinit {
            for pid in pids { kill(pid, SIGKILL) }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// False also for an ended process that launchd hasn't collected yet.
    private static func isRunning(_ pid: Int32) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_status != UInt32(SZOMB)
    }

    @Test(arguments: ["polite", "stubborn"])
    func anOrphanEndsWithItsDescendants(_ manner: String) async throws {
        let fixture = try Fixture()
        let chatId = UUID()
        let arguments = [manner, "--chat", chatId.uuidString]
        let orphan = try await fixture.start(arguments)
        fixture.leftovers.record(pid: orphan.pid, chatId: chatId, arguments: arguments)
        #expect(fixture.leftovers.entries().map(\.process.pid) == [orphan.pid])

        await fixture.leftovers.end(chatId: UUID())
        #expect(HarnessFixtures.isAlive(orphan.pid), "another chat's launch leaves it")

        await fixture.leftovers.end(chatId: chatId)
        #expect(!Self.isRunning(orphan.pid))
        #expect(!Self.isRunning(orphan.child))
        #expect(fixture.leftovers.entries().isEmpty)
    }

    @Test func theAppsLaunchEndsEveryChatsOrphan() async throws {
        let fixture = try Fixture()
        var orphans: [Int32] = []
        for _ in 0 ..< 2 {
            let chatId = UUID()
            let orphan = try await fixture.start(["polite", chatId.uuidString])
            fixture.leftovers.record(pid: orphan.pid, chatId: chatId, arguments: ["polite", chatId.uuidString])
            orphans.append(orphan.pid)
        }
        await fixture.leftovers.end()
        #expect(orphans.allSatisfy { !Self.isRunning($0) })
    }

    @Test func aReusedPidIsLeftAlone() async throws {
        let fixture = try Fixture()
        let chatId = UUID()
        let arguments = ["polite", chatId.uuidString]
        let other = try await fixture.start(arguments)
        fixture.leftovers.record(pid: other.pid, chatId: chatId, arguments: arguments)
        let entry = try #require(fixture.leftovers.entries().first)
        // The recorded process started a moment earlier.
        try fixture.write([
            .init(
                process: .init(
                    pid: other.pid,
                    startSeconds: entry.process.startSeconds - 1,
                    startMicroseconds: entry.process.startMicroseconds
                ),
                chatId: chatId,
                argumentCount: entry.argumentCount,
                argumentDigest: entry.argumentDigest
            )
        ])
        await fixture.leftovers.end()
        #expect(HarnessFixtures.isAlive(other.pid) && HarnessFixtures.isAlive(other.child))
        #expect(fixture.leftovers.entries().isEmpty, "the stale entry goes")
    }

    @Test func anUnrelatedProcessOfTheSameProgramIsLeftAlone() async throws {
        let fixture = try Fixture()
        let chatId = UUID()
        // The user's own, never recorded, even with the chat's arguments.
        let own = try await fixture.start(["polite", chatId.uuidString])
        // Recorded pid and start time, but not the chat's command line.
        let different = try await fixture.start(["polite", "--resume", "something-else"])
        fixture.leftovers.record(pid: different.pid, chatId: chatId, arguments: ["polite", chatId.uuidString])
        // Without arguments nothing tells whose it is.
        let bare = try await fixture.start([])
        fixture.leftovers.record(pid: bare.pid, chatId: chatId, arguments: [])
        await fixture.leftovers.end(chatId: chatId)
        await fixture.leftovers.end()
        for process in [own, different, bare] {
            #expect(HarnessFixtures.isAlive(process.pid) && HarnessFixtures.isAlive(process.child))
        }
    }

    @Test func aLiveChildIsLeftAloneAndStaysOnRecord() async throws {
        let fixture = try Fixture()
        let chatId = UUID()
        let arguments = ["polite", chatId.uuidString]
        let child = try await fixture.start(arguments, orphan: false)
        fixture.leftovers.record(pid: child.pid, chatId: chatId, arguments: arguments)
        await fixture.leftovers.end(chatId: chatId)
        await fixture.leftovers.end()
        #expect(HarnessFixtures.isAlive(child.pid) && HarnessFixtures.isAlive(child.child))
        #expect(fixture.leftovers.entries().map(\.process.pid) == [child.pid])
    }

    @Test func aChatsNewProcessStartsAfterItsLeftoverEnded() async throws {
        let fixture = try Fixture()
        let chatId = UUID()
        let arguments = ["polite", chatId.uuidString]
        let orphan = try await fixture.start(arguments)
        HarnessLeftovers.shared.record(pid: orphan.pid, chatId: chatId, arguments: arguments)

        let pi = try HarnessFixtures.writeExecutable(
            HarnessFixtures.fakePiScript,
            named: "fake-pi",
            in: fixture.directory
        )
        let runtime = HarnessRuntime(
            name: "Fake Pi",
            kind: .piRPC,
            executable: pi.path,
            arguments: ["--mode", "rpc"]
        )
        let session = HarnessSession(chatId: chatId)
        let context = HarnessFixtures.context(
            runtime: runtime,
            chatId: chatId,
            workingDirectory: fixture.directory
        )
        _ = try await HarnessFixtures.collect(session.send(HarnessUserMessage(text: "hi"), context: context))

        #expect(!Self.isRunning(orphan.pid) && !Self.isRunning(orphan.child))
        let pid = try #require(await session.processId)
        func recorded() -> [Int32] {
            HarnessLeftovers.shared.entries().filter { $0.chatId == chatId }.map(\.process.pid)
        }
        #expect(recorded() == [pid])
        await session.close(grace: 2)
        for _ in 0 ..< 50 where !recorded().isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(recorded().isEmpty)
    }
}
