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
//  A reply never waits for any of this for longer than `replyWait`.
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
    /// Calls behind these aren't kept at all; nobody can ask for them.
    static let maxCalls = ChatToolDetailsFeature.maxOffset + 1
    /// Names and ids come from another runtime.
    static let maxNameBytes = 256
    /// How long the end of a reply waits for its calls, and a reader.
    static let replyWait = Duration.seconds(1)
    static let readWait = Duration.seconds(2)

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

        func call(_ id: String) -> ChatToolCallRecord? { indexes[id].map { calls[$0] } }

        fileprivate mutating func index(of id: String, name: String) -> Int? {
            if let index = indexes[id] { return index }
            // A result of something never begun: a subagent's own call.
            guard !name.isEmpty, calls.count < ChatToolTraces.maxCalls else { return nil }
            indexes[id] = calls.count
            func short(_ text: String) -> String { ChatsAPI.cappedText(text, to: ChatToolTraces.maxNameBytes).text }
            calls.append(ChatToolCallRecord(id: short(id), name: short(name)))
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
        var secrets: (@Sendable () -> ToolSecrets)?
        var mask: ToolDetailMask?
        /// When a secret couldn't be read last.
        var refusedAt: ContinuousClock.Instant?
        /// The reply is over; the calls are only to be saved.
        var isOver = false
        var failedSaves = 0
    }

    private struct File {
        var size: Int
        var date: Date
    }

    private let queue = DispatchQueue(label: "ai.osaurus.chat-tool-traces", qos: .userInitiated)
    /// Reads and masks for whoever asks, not to hold up what is being kept.
    private let readers = DispatchQueue(
        label: "ai.osaurus.chat-tool-traces.read",
        qos: .userInitiated,
        attributes: .concurrent
    )
    /// Changed on `queue` only, read from anywhere.
    private let live = OSAllocatedUnfairLock<[Key: Live]>(initialState: [:])
    private let isOn: @Sendable () -> Bool
    private let retryInterval: TimeInterval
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
    init(
        retryInterval: TimeInterval = 2,
        maxDiskBytes: Int = 256 * 1024 * 1024,
        isOn: @escaping @Sendable () -> Bool = { ChatToolDetailsFeature.isOn }
    ) {
        self.isOn = isOn
        self.retryInterval = retryInterval
        self.maxDiskBytes = maxDiskBytes
    }

    // MARK: - What a reply does

    /// A reply begins whose calls have details. `folder` is the chat's;
    /// `secrets` are read off the caller's thread. While one can't be read,
    /// calls keep only their name, status and duration, for good.
    func begin(_ key: Key, folder: URL?, secrets: @escaping @Sendable () -> ToolSecrets) {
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
            if keepsDetails(of: id, in: key), let mask = Self.mask(of: &work) {
                cut = Self.arguments(json, mask: mask)
            }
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
            let mask = keepsDetails(of: result.callId, in: key) ? Self.mask(of: &work) : nil
            if let mask {
                output = result.output.map { mask.cut($0, to: Self.maxOutputBytes) }
                changes = result.changes.map { Self.change($0, folder: work.folder, mask: mask) }
            }
            return { [output, changes, isKept = mask != nil] live in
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

    /// Returns once everything said so far is masked and can be read, or
    /// after `limit`: the rest follows on its own.
    func settle(within limit: Duration) async {
        await withCheckedContinuation { continuation in
            let waiting = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: continuation)
            @Sendable func go() {
                waiting.withLock { waiting in
                    defer { waiting = nil }
                    return waiting
                }?.resume()
            }
            queue.async { go() }
            let seconds = Double(limit.components.seconds) + Double(limit.components.attoseconds) / 1e18
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) { go() }
        }
    }

    /// The chat's reply is over, its transcript handed to the store: the calls
    /// are saved now. Not before: after a crash no transcript has the turn.
    func end(_ chat: UUID) {
        queue.async { [self] in
            for key in work.keys where key.chat == chat {
                work[key]?.isOver = true
                close(key)
            }
        }
    }

    /// Everything kept begins here, so nothing is while the feature is off.
    private func open(_ key: Key) {
        guard isOn() else { return }
        readFolder()
        // What comes after a turn was saved is too late.
        guard work[key] == nil, files[key] == nil else { return }
        work[key] = Work()
        unsaved.insert(key)
        live.withLock { $0[key] = Live() }
    }

    /// Changes a turn on `queue`. One that is over, or whose chat was deleted,
    /// takes nothing more. `prepare` does the slow part; what it returns runs
    /// under the lock.
    private func change(_ key: Key, prepare: @escaping @Sendable (inout Work) -> @Sendable (inout Live) -> Void) {
        queue.async { [self] in
            guard var state = work[key], !state.isOver else { return }
            let apply = prepare(&state)
            work[key] = state
            live.withLock { live in
                guard live[key] != nil else { return }
                // In place: a turn can have thousands of calls.
                apply(&live[key]!)
            }
        }
    }

    // MARK: - Masking

    /// Nil while one of the agent's secrets can't be read.
    private static func mask(of work: inout Work) -> ToolDetailMask? {
        if let mask = work.mask { return mask }
        if let refused = work.refusedAt, ContinuousClock.now - refused < .seconds(1) { return nil }
        work.mask = ToolDetailMask(work.secrets?() ?? ToolSecrets())
        work.refusedAt = work.mask == nil ? .now : nil
        return work.mask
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

    /// The error of a save during a change of the storage key.
    private struct KeyIsChanging: Error {}

    /// Saves a turn that is over and forgets it, or tries again later. Until
    /// then it is read from memory.
    private func close(_ key: Key) {
        guard let state = work[key] else { return }
        do {
            let calls = callsToSave(key)
            if !calls.isEmpty { try write(ChatToolCallRecord.encode(calls), of: key) }
        } catch {
            let isWaiting = error is KeyIsChanging
            if !isWaiting {
                // The error names a file, never its contents.
                Self.log.error("save failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
                work[key]?.failedSaves += 1
            }
            if isWaiting || state.failedSaves < 5 {
                queue.asyncAfter(deadline: .now() + retryInterval) { [self] in close(key) }
                return
            }
        }
        work[key] = nil
        live.withLock { $0[key] = nil }
    }

    /// A secret stored since the reply began is masked too. One that is gone
    /// may still be in a text: it stays masked.
    private func callsToSave(_ key: Key) -> [ChatToolCallRecord] {
        let calls = current(key)?.calls ?? []
        guard let read = work[key]?.secrets else { return calls }
        let now = read()
        guard now.isComplete else { return calls.map(\.withoutDetails) }
        guard let known = work[key]?.mask?.secrets, case let all = known.merging(now.values, uniquingKeysWith: { $1 }),
            all != known
        else { return calls }
        let mask = ToolDetailMask(secrets: all)
        work[key]?.mask = mask
        return live.withLock { live in
            live[key]?.mask(by: mask)
            return live[key]?.calls ?? []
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
        // Not with a key that is being replaced, nor waiting for the new one:
        // a reply's end would wait too.
        let epoch = StorageMutationGate.mutationEpoch
        guard !StorageMutationGate.isRotationInFlight else { throw KeyIsChanging() }
        let url = Self.url(of: key)
        try EncryptedFileStore.writePolicyAware(data, toPlaintextURL: url)
        if let file = EncryptedFileStore.existingTwin(forPlaintextURL: url) {
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        guard epoch == StorageMutationGate.mutationEpoch else { throw KeyIsChanging() }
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

    /// The calls of the turns that made any. Those at `detailed` of each come
    /// with their details, masked with `mask` once more.
    func calls(
        in chat: UUID,
        turns: [UUID],
        detailed: Range<Int> = 0 ..< 0,
        mask: ToolDetailMask = .none
    ) async -> [UUID: [ChatToolCallRecord]] {
        guard isOn() else { return [:] }
        await settle(within: Self.readWait)
        return await withCheckedContinuation { continuation in
            readers.async { [self] in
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
        let url = Self.url(of: key)
        guard EncryptedFileStore.existingTwin(forPlaintextURL: url) != nil else { return nil }
        do {
            let data = try EncryptedFileStore.readPolicyAware(plaintextURL: url)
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

    /// These turns were deleted by name. Emptying a chat isn't followed by a
    /// save that says what is left.
    func turnsDeleted(_ turns: Set<UUID>, in chat: UUID) {
        guard !turns.isEmpty else { return }
        queue.async { [self] in
            readFolder()
            for key in turns.map({ Key(chat: chat, turn: $0) }) {
                work[key] = nil
                live.withLock { $0[key] = nil }
                unsaved.remove(key)
                if files[key] != nil { remove(key) }
            }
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

    /// Removes what a quit left behind between a chat's deletion and that of
    /// its files.
    func removeLeftovers() {
        let start = Date()
        DispatchQueue.global(qos: .utility).async { [self] in
            // Not when the chats can't be read, or there are none (yet).
            guard let chats = SyncConversationStore.shared.existingSessionIds(), !chats.isEmpty else { return }
            removeLeftovers(besides: chats, before: start)
        }
    }

    func removeLeftovers(besides chats: Set<UUID>, before date: Date) {
        queue.async { [self] in
            readFolder()
            for (key, file) in files
            where !chats.contains(key.chat) && file.date < date && work[key] == nil && !unsaved.contains(key) {
                remove(key)
            }
        }
    }

    #if DEBUG
        /// Returns once everything handed over so far is done.
        func drainForTesting() async { await withCheckedContinuation { done in queue.async { done.resume() } } }
    #endif
}
