//
//  ChatToolTraces.swift
//  osaurus
//
//  The tool calls Claude Code, Pi or a remote agent made for a chat, kept for
//  the owner's phone (`chat_tool_details`). The transcript has none of them:
//  the Mac shows a row while a call runs and forgets it with the window. Only
//  Claude Code says what a call was given and gave back; of the others the
//  name, status and duration are kept.
//
//  One file per turn in `chat-history/tool-details/`, written through the
//  at-rest encryption policy like the rest of the chat history. Texts are
//  masked (`ToolDetailMask`) before they are kept, in memory too. They stay
//  on this Mac and go nowhere but to the owner: not to Sync, an export, the
//  search index, a model or a log.
//

import Foundation
import os

final class ChatToolTraces: @unchecked Sendable {
    static let shared = ChatToolTraces()

    /// The most bytes kept of one text in a call's arguments, of all its
    /// arguments, its output and a diff.
    static let maxArgumentBytes = 16 * 1024
    static let maxArgumentsBytes = 64 * 1024
    static let maxOutputBytes = 64 * 1024
    static let maxDiffBytes = 32 * 1024
    /// Later calls of a turn, and those past its bytes, keep only their name,
    /// status and duration.
    static let maxDetailedCalls = 500
    static let maxTurnBytes = 2 * 1024 * 1024

    private static let log = Logger(subsystem: "ai.osaurus", category: "chat.tools")

    static var folder: URL { OsaurusPaths.chatHistory().appendingPathComponent("tool-details", isDirectory: true) }

    struct Key: Hashable, Sendable {
        var chat: UUID
        var turn: UUID
    }

    /// The calls of a turn being written.
    struct Live: Sendable {
        fileprivate(set) var calls: [ChatToolCallRecord] = []
        private(set) var indexes: [String: Int] = [:]
        fileprivate var startedAt: [Date] = []
        fileprivate var bytes = 0
        fileprivate var isChanged = false

        func call(_ id: String) -> ChatToolCallRecord? { indexes[id].map { calls[$0] } }

        fileprivate mutating func index(of id: String, name: String) -> Int? {
            if let index = indexes[id] { return index }
            // A result of something never begun: a subagent's own call.
            guard !name.isEmpty else { return nil }
            indexes[id] = calls.count
            calls.append(ChatToolCallRecord(id: id, name: name))
            startedAt.append(Date())
            return calls.count - 1
        }

        fileprivate mutating func finish(_ index: Int, isError: Bool) {
            calls[index].status = isError ? .error : .ok
            let duration = Date().timeIntervalSince(startedAt[index])
            calls[index].durationMs = max(0, Int((duration * 1000).rounded()))
        }

        /// Keeps what `body` adds, unless the turn has too much already.
        fileprivate mutating func keep(at index: Int, _ body: (inout ChatToolCallRecord.Details) -> Void) {
            let old = calls[index].details
            var new = old
            body(&new)
            if bytes - old.size + new.size > ChatToolTraces.maxTurnBytes {
                new = old
                new.truncated = true
            }
            bytes += new.size - old.size
            calls[index].details = new
        }

        fileprivate mutating func mask(by mask: ToolDetailMask) {
            for index in calls.indices { calls[index].details = calls[index].details.masked(by: mask) }
            bytes = calls.reduce(0) { $0 + $1.details.size }
        }
    }

    /// What only `queue` uses of a turn being written.
    private struct Work {
        var folder: URL?
        var secrets: (@Sendable () -> [String: String])?
        var mask: ToolDetailMask?
        var savedAt: ContinuousClock.Instant?
        var isSaveScheduled = false
    }

    private struct File {
        var size: Int
        var date: Date
    }

    private let queue = DispatchQueue(label: "ai.osaurus.chat-tool-traces", qos: .userInitiated)
    /// Changed on `queue` only, read from anywhere.
    private let live = OSAllocatedUnfairLock<[Key: Live]>(initialState: [:])
    private let saveInterval: Duration
    private let maxDiskBytes: Int
    // On `queue`.
    private var work: [Key: Work] = [:]
    /// Turns of this launch that no saved transcript has held yet. A missing
    /// one isn't deleted, only not stored so far.
    private var unsaved: Set<Key> = []
    /// The files in `filesFolder`.
    private var files: [Key: File] = [:]
    private var filesFolder: URL?
    private var diskBytes = 0

    /// `maxDiskBytes`: for all chats; the oldest turns go first.
    init(saveInterval: Duration = .seconds(5), maxDiskBytes: Int = 256 * 1024 * 1024) {
        self.saveInterval = saveInterval
        self.maxDiskBytes = maxDiskBytes
    }

    // MARK: - What a reply does

    /// A reply begins whose calls have details. `folder` is the chat's;
    /// `secrets` are read off the caller's thread, for every save.
    func begin(_ key: Key, folder: URL?, secrets: @escaping @Sendable () -> [String: String]) {
        queue.async { [self] in
            open(key)
            work[key]?.folder = folder
            work[key]?.secrets = secrets
        }
    }

    func started(_ id: String, name: String, in key: Key) {
        change(key) { _ in { live in _ = live.index(of: id, name: name) } }
    }

    func finished(_ id: String, name: String, isError: Bool, in key: Key) {
        change(key) { _ in
            { live in
                guard let index = live.index(of: id, name: name), live.calls[index].status == .pending else { return }
                live.finish(index, isError: isError)
            }
        }
    }

    func arguments(_ json: Data, of id: String, name: String, in key: Key) {
        change(key) { [self] work in
            var cut: (text: String, truncated: Bool)?
            if keepsDetails(of: id, in: key) { cut = Self.arguments(json, mask: Self.mask(of: &work)) }
            return { [cut] live in
                guard let index = live.index(of: id, name: name) else { return }
                live.keep(at: index) { details in
                    details.arguments = cut?.text
                    details.truncated = cut?.truncated ?? true
                }
            }
        }
    }

    func result(_ result: HarnessToolResult, in key: Key) {
        change(key) { [self] work in
            var output: (text: String, truncated: Bool)?
            var changes: [ChatToolCallRecord.Change] = []
            let isKept = keepsDetails(of: result.callId, in: key)
            if isKept {
                let mask = Self.mask(of: &work)
                output = result.output.map { mask.cut($0, to: Self.maxOutputBytes) }
                changes = result.changes.map { Self.change($0, folder: work.folder, mask: mask) }
            }
            return { [output, changes] live in
                // Without a name: a subagent's own call was never begun.
                guard let index = live.index(of: result.callId, name: "") else { return }
                live.finish(index, isError: result.isError)
                live.keep(at: index) { details in
                    details.output = output?.text
                    details.truncated = details.truncated || output?.truncated == true || !isKept
                    details.changes = changes.isEmpty ? nil : changes
                }
            }
        }
    }

    /// Whether the call is among the turn's first ones, so it needs masking.
    private func keepsDetails(of id: String, in key: Key) -> Bool {
        live.withLock { live in
            guard let turn = live[key] else { return false }
            return turn.indexes[id] ?? turn.calls.count < Self.maxDetailedCalls
        }
    }

    /// What a remote agent's stream says of a tool it ran.
    func note(_ trace: StreamingAgentToolHint.Trace, as id: String, in key: Key) {
        queue.async { [self] in open(key) }
        if trace.phase == "started" {
            started(id, name: trace.name, in: key)
        } else {
            finished(id, name: trace.name, isError: trace.isError, in: key)
        }
    }

    /// Returns once everything said so far of the chat's calls is saved.
    func save(_ chat: UUID) async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                for key in work.keys where key.chat == chat { save(key) }
                continuation.resume()
            }
        }
    }

    /// The chat's reply is over.
    func end(_ chat: UUID) {
        queue.async { [self] in
            for key in work.keys where key.chat == chat {
                // One that can't be written stays in memory until the app quits.
                guard save(key) else { continue }
                work[key] = nil
                live.withLock { $0[key] = nil }
            }
        }
    }

    private func open(_ key: Key) {
        guard work[key] == nil else { return }
        work[key] = Work()
        unsaved.insert(key)
        live.withLock { $0[key] = Live() }
    }

    /// Changes a turn on `queue`, then saves it when it is time. A turn that
    /// is over, or whose chat was deleted, takes nothing more. `prepare` does
    /// the slow part; what it returns runs under the lock.
    private func change(_ key: Key, prepare: @escaping @Sendable (inout Work) -> @Sendable (inout Live) -> Void) {
        queue.async { [self] in
            guard var state = work[key] else { return }
            let apply = prepare(&state)
            work[key] = state
            live.withLock { live in
                guard live[key] != nil else { return }
                // In place: a turn can have thousands of calls.
                apply(&live[key]!)
                live[key]?.isChanged = true
            }
            saveWhenDue(key)
        }
    }

    // MARK: - Masking

    private static func mask(of work: inout Work) -> ToolDetailMask {
        if let mask = work.mask { return mask }
        let mask = ToolDetailMask(secrets: work.secrets?() ?? [:])
        work.mask = mask
        return mask
    }

    private static func change(
        _ change: HarnessToolResult.FileChange,
        folder: URL?,
        mask: ToolDetailMask
    ) -> ChatToolCallRecord.Change {
        let diff = change.diff.map { mask.cut($0, to: maxDiffBytes) }
        return ChatToolCallRecord.Change(
            path: mask.cut(path(change.path, in: folder), to: 4096).text,
            isNew: change.isNew,
            added: change.added,
            removed: change.removed,
            diff: diff?.text,
            truncated: diff?.truncated ?? false
        )
    }

    /// Every text in the arguments is masked and cut by itself, so they stay
    /// JSON; then the whole, where a name says what its value is.
    private static func arguments(_ json: Data, mask: ToolDetailMask) -> (text: String, truncated: Bool) {
        guard let object = try? JSONSerialization.jsonObject(with: json) else {
            return mask.cut(String(decoding: json, as: UTF8.self), to: maxArgumentsBytes)
        }
        var truncated = false
        func clean(_ value: Any) -> Any {
            switch value {
            case let text as String:
                let cut = mask.cut(text, to: maxArgumentBytes)
                truncated = truncated || cut.truncated
                return cut.text
            case let list as [Any]: return list.map(clean)
            case let object as [String: Any]: return object.mapValues(clean)
            default: return value
            }
        }
        let cleaned = clean(object)
        guard let data = try? JSONSerialization.data(withJSONObject: cleaned, options: .osaurusCanonical) else {
            return ("{}", true)
        }
        let whole = mask.cut(String(decoding: data, as: UTF8.self), to: maxArgumentsBytes)
        return (whole.text, truncated || whole.truncated)
    }

    /// Relative when it is in the chat's folder, however either is spelled.
    private static func path(_ path: String, in folder: URL?) -> String {
        guard let folder else { return path }
        func spellings(_ path: String) -> [String] {
            let url = URL(fileURLWithPath: path)
            // The file itself may be gone; its folder rarely is.
            let real = url.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(url.lastPathComponent)
            return [url.standardizedFileURL.path, real.path]
        }
        for root in spellings(folder.path) + [folder.resolvingSymlinksInPath().path] where root.count > 1 {
            for spelling in spellings(path) where spelling.hasPrefix(root + "/") {
                return String(spelling.dropFirst(root.count + 1))
            }
        }
        return path
    }

    // MARK: - Saving

    private func saveWhenDue(_ key: Key) {
        guard let state = work[key], !state.isSaveScheduled else { return }
        let wait = state.savedAt.map { saveInterval - (ContinuousClock.now - $0) } ?? .zero
        guard wait > .zero else {
            save(key)
            return
        }
        work[key]?.isSaveScheduled = true
        let seconds = Double(wait.components.seconds) + Double(wait.components.attoseconds) / 1e18
        queue.asyncAfter(deadline: .now() + seconds) { [self] in
            guard work[key] != nil else { return }
            work[key]?.isSaveScheduled = false
            save(key)
        }
    }

    /// False when the turn couldn't be written.
    @discardableResult
    private func save(_ key: Key) -> Bool {
        guard let calls = live.withLock({ $0[key].flatMap { $0.isChanged ? $0.calls : nil } }) else { return true }
        var saved = calls
        // A secret stored since the last save is masked too. One that is gone
        // may only be unreadable, with the Keychain locked: it stays masked.
        if let known = work[key]?.mask?.secrets, let now = work[key]?.secrets?(),
            case let secrets = known.merging(now, uniquingKeysWith: { _, new in new }), secrets != known
        {
            let mask = ToolDetailMask(secrets: secrets)
            work[key]?.mask = mask
            saved = live.withLock { live in
                live[key]?.mask(by: mask)
                return live[key]?.calls ?? []
            }
        }
        work[key]?.savedAt = .now
        do {
            try write(ChatToolCallRecord.encode(saved), of: key)
            live.withLock { $0[key]?.isChanged = false }
            return true
        } catch {
            // The error names a file, never its contents.
            Self.log.error("save failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
            return false
        }
    }

    private func write(_ data: Data, of key: Key) throws {
        readFolder()
        let folder = Self.folder
        let manager = FileManager.default
        if !manager.fileExists(atPath: folder.path) {
            try manager.createDirectory(
                at: folder,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        // Not with a key that is being replaced.
        if StorageEncryptionPolicy.shared.isEncryptionEnabled { StorageMutationGate.blockingAwaitNotMutating() }
        let url = Self.url(of: key)
        try EncryptedFileStore.writePolicyAware(data, toPlaintextURL: url)
        if let file = EncryptedFileStore.existingTwin(forPlaintextURL: url) {
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        diskBytes += data.count - (files[key]?.size ?? 0)
        files[key] = File(size: data.count, date: Date())
        guard diskBytes > maxDiskBytes else { return }
        for (old, _) in files.sorted(by: { $0.value.date < $1.value.date }) where work[old] == nil {
            remove(old)
            if diskBytes <= maxDiskBytes { break }
        }
    }

    // MARK: - Files

    private static func url(of key: Key) -> URL {
        folder.appendingPathComponent("\(key.chat.uuidString).\(key.turn.uuidString).json")
    }

    private func remove(_ key: Key) {
        EncryptedFileStore.removeTwins(forPlaintextURL: Self.url(of: key))
        diskBytes -= files.removeValue(forKey: key)?.size ?? 0
    }

    /// Learns which files there are, once.
    private func readFolder() {
        let folder = Self.folder
        guard filesFolder != folder else { return }
        (filesFolder, files, diskBytes) = (folder, [:], 0)
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let all = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        for url in all ?? [] {
            let parts = url.lastPathComponent.split(separator: ".").map(String.init)
            guard parts.count >= 3, parts[2] == "json", let chat = UUID(uuidString: parts[0]),
                let turn = UUID(uuidString: parts[1])
            else { continue }
            let values = try? url.resourceValues(forKeys: keys)
            let size = values?.fileSize ?? 0
            diskBytes += size - (files[Key(chat: chat, turn: turn)]?.size ?? 0)
            files[Key(chat: chat, turn: turn)] = File(size: size, date: values?.contentModificationDate ?? .distantPast)
        }
    }

    // MARK: - Reading

    /// The calls of a turn being written, as they are now.
    func current(_ key: Key) -> Live? { live.withLock { $0[key] } }

    /// The calls of the turns that made any. The first `detailed` of each
    /// come with their details, masked with `secrets` once more.
    func calls(
        in chat: UUID,
        turns: [UUID],
        detailed: Range<Int> = 0 ..< 0,
        secrets: [String: String] = [:]
    ) async -> [UUID: [ChatToolCallRecord]] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                readFolder()
                let mask = ToolDetailMask(secrets: secrets)
                var found: [UUID: [ChatToolCallRecord]] = [:]
                for turn in turns {
                    let key = Key(chat: chat, turn: turn)
                    guard var calls = current(key)?.calls ?? stored(key, details: !detailed.isEmpty) else { continue }
                    for index in detailed.clamped(to: calls.indices) {
                        calls[index].details = calls[index].details.masked(by: mask)
                    }
                    found[turn] = calls
                }
                continuation.resume(returning: found)
            }
        }
    }

    func hasAny(in chat: UUID) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                readFolder()
                continuation.resume(returning: files.keys.contains { $0.chat == chat })
            }
        }
    }

    private func stored(_ key: Key, details: Bool) -> [ChatToolCallRecord]? {
        guard files[key] != nil else { return nil }
        do {
            let data = try EncryptedFileStore.readPolicyAware(plaintextURL: Self.url(of: key))
            return try ChatToolCallRecord.decode(data, details: details)
        } catch {
            Self.log.error("read failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
            return nil
        }
    }

    // MARK: - Deleting

    func chatDeleted(_ chat: UUID) {
        queue.async { [self] in
            readFolder()
            for key in work.keys where key.chat == chat { work[key] = nil }
            live.withLock { live in live = live.filter { $0.key.chat != chat } }
            unsaved = unsaved.filter { $0.chat != chat }
            for key in files.keys where key.chat == chat { remove(key) }
        }
    }

    /// The chat's transcript now has these turns: what was kept for others
    /// goes. A save without any turns changes only what the chat is called.
    func transcriptChanged(_ chat: UUID, turns: [ChatTurnData]) {
        guard !turns.isEmpty else { return }
        queue.async { [self] in
            readFolder()
            let gone = files.keys.filter { $0.chat == chat && work[$0] == nil }
            guard !gone.isEmpty || !unsaved.isEmpty else { return }
            let kept = Set(turns.map(\.id))
            for key in gone where !kept.contains(key.turn) && !unsaved.contains(key) { remove(key) }
            unsaved = unsaved.filter { $0.chat != chat || !kept.contains($0.turn) }
        }
    }

    #if DEBUG
        /// Returns once everything handed over so far is done.
        func drainForTesting() async { await withCheckedContinuation { done in queue.async { done.resume() } } }
    #endif
}
