//
//  HarnessLeftovers.swift
//  osaurus
//
//  Ends harness processes that outlived the Osaurus that started them.
//
//  A closed stdin doesn't end Claude Code at once: it finishes its turn and
//  waits for its background commands and subagents, which can start more
//  (https://code.claude.com/docs/en/headless#background-tasks-at-exit). When
//  Osaurus is killed, such a process works on while the next Osaurus starts a
//  second one for the same chat. So each process is written down in
//  `~/.osaurus/harness/processes.json`, and what is left of an earlier run is
//  ended at launch and before its chat gets a new process.
//

import CryptoKit
import Darwin
import Foundation
import os

final class HarnessLeftovers: @unchecked Sendable {
    static let shared = HarnessLeftovers()

    /// One process, told apart from a later one that got its pid.
    struct Identity: Codable, Hashable, Sendable {
        let pid: Int32
        let startSeconds: UInt64
        let startMicroseconds: UInt64
    }

    struct Entry: Codable, Equatable, Sendable {
        let process: Identity
        let chatId: UUID
        /// The arguments it was launched with, which can hold the chat's
        /// prompt: only their number and digest are kept.
        let argumentCount: Int
        let argumentDigest: String
    }

    private static let log = Logger(subsystem: "com.dinoki.osaurus", category: "HarnessLeftovers")

    private let lock = NSLock()
    private let file: URL?
    private let termGrace: TimeInterval

    init(file: URL? = nil, termGrace: TimeInterval = 3) {
        self.file = file
        self.termGrace = termGrace
    }

    // MARK: - The record

    func record(pid: Int32, chatId: UUID, arguments: [String]) {
        guard let info = Self.info(pid) else { return }
        let entry = Entry(
            process: info.identity,
            chatId: chatId,
            argumentCount: arguments.count,
            argumentDigest: Self.digest(arguments)
        )
        edit { $0 = $0.filter { $0.process.pid != pid } + [entry] }
    }

    func forget(pid: Int32) {
        edit { $0.removeAll { $0.process.pid == pid } }
    }

    func entries() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return load()
    }

    private var url: URL { file ?? HarnessScratch.root().appendingPathComponent("processes.json") }

    private func load() -> [Entry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    private func edit(_ change: (inout [Entry]) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        let before = load()
        var entries = before
        change(&entries)
        guard entries != before else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(entries).write(to: url, options: .atomic)
        } catch {
            Self.log.error("Harness processes not recorded: \(error, privacy: .public)")
        }
    }

    // MARK: - Ending leftovers

    /// Ends what an earlier Osaurus left running for `chatId`, or for every
    /// chat when nil, and returns once it is gone.
    func end(chatId: UUID? = nil) async {
        // Detached: a stopped message must not cut the wait short.
        await Task.detached { [self] in
            await withTaskGroup(of: Void.self) { group in
                for entry in entries() where chatId == nil || entry.chatId == chatId {
                    group.addTask { await self.end(entry) }
                }
            }
        }.value
    }

    private func end(_ entry: Entry) async {
        guard let info = Self.info(entry.process.pid), info.identity == entry.process,
            Self.runs(entry.process.pid, entry)
        else {
            // It ended, or the pid is another process's by now.
            return edit { $0.removeAll { $0 == entry } }
        }
        // launchd takes over a process whose parent died. Any other parent is
        // alive: this Osaurus, or another one that still uses the process.
        guard info.parent == 1 else { return }

        // They can only be found through it, so before it ends.
        var family = Self.descendants(of: entry.process.pid)
        // Osaurus itself, started from that harness's shell.
        guard !family.contains(where: { $0.pid == getpid() }) else { return }
        Self.log.notice(
            "Ending harness pid \(entry.process.pid, privacy: .public) left over for chat \(entry.chatId.uuidString, privacy: .public)"
        )
        Self.signal(entry.process, SIGTERM)
        await wait(termGrace) {
            family.formUnion(Self.descendants(of: entry.process.pid))
            return !Self.isRunning(entry.process)
        }
        Self.signal(entry.process, SIGKILL)
        for process in family { Self.signal(process, SIGTERM) }
        await wait(1) { !family.contains(where: Self.isRunning) }
        for process in family { Self.signal(process, SIGKILL) }
        await wait(1) { !Self.isRunning(entry.process) && !family.contains(where: Self.isRunning) }
        if !Self.isRunning(entry.process) { edit { $0.removeAll { $0 == entry } } }
    }

    private func wait(_ seconds: TimeInterval, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    // MARK: - Processes

    /// Nil when there is no such process, or it only waits to be collected.
    private static func info(_ pid: Int32) -> (identity: Identity, parent: UInt32)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != UInt32(SZOMB)
        else { return nil }
        let identity = Identity(
            pid: pid,
            startSeconds: info.pbi_start_tvsec,
            startMicroseconds: info.pbi_start_tvusec
        )
        return (identity, info.pbi_ppid)
    }

    private static func isRunning(_ process: Identity) -> Bool { info(process.pid)?.identity == process }

    private static func signal(_ process: Identity, _ signal: Int32) {
        if isRunning(process) { kill(process.pid, signal) }
    }

    private static func descendants(of pid: Int32) -> Set<Identity> {
        var found: Set<Identity> = []
        var next = [pid]
        while let parent = next.popLast() {
            for child in children(of: parent) {
                guard let identity = info(child)?.identity, found.insert(identity).inserted else { continue }
                next.append(child)
            }
        }
        return found
    }

    private static func children(of pid: Int32) -> [Int32] {
        var pids = [Int32](repeating: 0, count: 4096)
        let size = Int32(pids.count * MemoryLayout<Int32>.size)
        let bytes = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), &pids, size)
        return pids.prefix(max(0, Int(bytes)) / MemoryLayout<Int32>.size).filter { $0 > 1 }
    }

    /// Whether the process's command line ends with the recorded arguments. A
    /// script's begins with its interpreter.
    private static func runs(_ pid: Int32, _ entry: Entry) -> Bool {
        guard entry.argumentCount > 0, let line = commandLine(pid), line.count > entry.argumentCount
        else { return false }
        return digest(Array(line.suffix(entry.argumentCount))) == entry.argumentDigest
    }

    private static func digest(_ arguments: [String]) -> String {
        SHA256.hash(data: Data(arguments.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// `KERN_PROCARGS2`: the argument count, the executable's path, zeros,
    /// then the arguments, each ended by a zero.
    private static func commandLine(_ pid: Int32) -> [String]? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var rest = bytes[MemoryLayout<Int32>.size ..< size].drop { $0 != 0 }.drop { $0 == 0 }
        var arguments: [String] = []
        while arguments.count < count, let end = rest.firstIndex(of: 0) {
            arguments.append(String(decoding: rest[..<end], as: UTF8.self))
            rest = rest[(end + 1)...]
        }
        return arguments.count == count ? arguments : nil
    }
}
