//
//  ChatEventHub.swift
//  osaurus
//
//  The event stream of a chat, `GET /chats/{id}/events`
//  (docs/CHAT_MESSAGES.md). `ChatEventWatcher` hands over what the chat
//  looks like now; the hub turns the difference into events on a queue of
//  its own, keeps the last ones for a client that reconnects, and passes
//  them to every open stream. Nothing here waits for a client.
//

import Foundation
import os

/// What a chat shows at one moment.
struct ChatEventFrame: Sendable {
    struct Reply: Equatable, Sendable {
        var id: UUID?
        var turnId: UUID?
    }
    struct Text: Sendable {
        var turnId: UUID
        var content: String
    }
    struct Tool: Equatable, Sendable {
        enum Status: String, Sendable { case running, ok, error, unknown }
        var turnId: UUID
        var id: String
        var name: String
        var status: Status
        var arguments: String
        var output: String?
        var durationMs: Int?
        var changes: [ChatToolCallRecord.Change]?
        /// Arguments or output were cut before.
        var isCut = false
    }

    /// Nil when the chat isn't replying.
    var reply: Reply?
    var texts: [Text] = []
    var tools: [Tool] = []
}

/// One open stream. Called on the hub's queue; must only hand the work on.
protocol ChatEventReceiver: AnyObject, Sendable {
    /// `fresh`: the frames stand on their own, after events were missed.
    func deliver(_ frames: [String], fresh: Bool)
    /// Nothing more comes.
    func end()
}

final class ChatEventHub: @unchecked Sendable {
    static let shared = ChatEventHub()

    static let maxEvents = 1_000
    static let maxBytes = 1024 * 1024
    static let maxStreamsPerChat = 4
    static let maxStreams = 16
    /// How long events are still collected after the last stream closed.
    static let linger: TimeInterval = 120
    /// The most UTF-8 bytes of a tool's arguments, of its output and of a diff.
    static let maxToolBytes = 8 * 1024
    /// `state` has the details of a reply's last tools only: a reply can use
    /// thousands.
    static let maxDetailedTools = 50

    enum ResyncReason: String {
        case unknownEventId = "unknown_event_id"
        case expired
        case slowClient = "slow_client"
    }

    private struct Event {
        let seq: Int64
        /// Empty for an event only one stream got: it holds the place of an
        /// id the client may come back with.
        let frame: String
    }

    private struct SentText {
        var raw = ""
        var text = ""
    }

    private final class Log {
        var events: [Event] = []
        var bytes = 0
        var receivers: [UUID: any ChatEventReceiver] = [:]
        var secrets: [String: String] = [:] {
            didSet { if secrets != oldValue { mask = ToolDetailMask(secrets: secrets) } }
        }
        var reply: ChatEventFrame.Reply?
        /// The reply whose `turn_finished` was sent.
        var finished: UUID?
        var textOrder: [UUID] = []
        var texts: [UUID: SentText] = [:]
        /// What each showed last: nil when it must be sent again.
        var tools: [(raw: ChatEventFrame.Tool?, data: String)] = []
        /// A secret can't be read: tools go out without their texts.
        var hidesDetails = false
        /// Where in `tools` a turn's call is.
        var toolIndexes: [UUID: [String: Int]] = [:]
        var mask = ToolDetailMask.none
        /// The `messages` array, as JSON.
        var messages = "[]"
        /// The features' fields of `state` (`members`), or empty.
        var fields = ""
        var setAsideAt: String?
    }

    private struct Streams {
        var open: Set<UUID> = []
        var closedAt: Date?
    }

    private let queue = DispatchQueue(label: "ai.osaurus.chat-events", qos: .userInitiated)
    private let streams = OSAllocatedUnfairLock<[UUID: Streams]>(initialState: [:])
    // On `queue`.
    private var logs: [UUID: Log] = [:]
    private var lastSeq: Int64 = 0
    /// Ids from another launch are never mistaken for this one's.
    private let epoch = String(format: "%08x", UInt32.random(in: 0 ... .max))

    // MARK: - Streams

    /// A place for one more stream, or nil when there are too many. Given
    /// back with `leave`.
    func reserve(_ chat: UUID) -> UUID? {
        streams.withLock { streams in
            guard streams[chat]?.open.count ?? 0 < Self.maxStreamsPerChat,
                streams.values.reduce(0, { $0 + $1.open.count }) < Self.maxStreams
            else { return nil }
            let token = UUID()
            streams[chat, default: Streams()].open.insert(token)
            return token
        }
    }

    func leave(_ chat: UUID, token: UUID, now: Date = Date()) {
        streams.withLock { streams in
            guard streams[chat]?.open.remove(token) != nil, streams[chat]?.open.isEmpty == true else { return }
            streams[chat]?.closedAt = now
        }
        queue.async { [self] in logs[chat]?.receivers[token] = nil }
    }

    var openStreams: Int { streams.withLock { $0.values.reduce(0) { $0 + $1.open.count } } }

    /// Whether events of the chat are still collected; forgets them when not.
    func isWanted(_ chat: UUID, now: Date) -> Bool {
        let wanted = streams.withLock { streams -> Bool in
            guard let state = streams[chat] else { return false }
            if !state.open.isEmpty { return true }
            if let closedAt = state.closedAt, now.timeIntervalSince(closedAt) < Self.linger { return true }
            streams[chat] = nil
            return false
        }
        if !wanted { queue.async { [self] in logs[chat] = nil } }
        return wanted
    }

    /// Starts a stream: what it missed since `lastEventId` when that is still
    /// held, else everything the chat shows now.
    func join(
        _ chat: UUID,
        token: UUID,
        receiver: any ChatEventReceiver,
        lastEventId: String?,
        frame: ChatEventFrame,
        messages: String,
        fields: String = "",
        setAsideAt: String? = nil,
        secrets: [String: String],
        hidesDetails: Bool = false
    ) {
        queue.async { [self] in
            guard streams.withLock({ $0[chat]?.open.contains(token) == true }) else { return }
            let log = logs[chat] ?? Log()
            logs[chat] = log
            setSecrets(secrets, hidesDetails: hidesDetails, log: log)
            log.messages = messages
            log.fields = fields
            log.setAsideAt = setAsideAt
            apply(frame, to: log)
            defer { log.receivers[token] = receiver }
            guard let lastEventId, !lastEventId.isEmpty else {
                return receiver.deliver([state(of: log)], fresh: true)
            }
            let parts = lastEventId.split(separator: "-", maxSplits: 1)
            guard parts.count == 2, parts[0] == epoch, let seq = Int64(parts[1]) else {
                return resync(receiver, log: log, reason: .unknownEventId)
            }
            guard let index = log.events.firstIndex(where: { $0.seq == seq }) else {
                return resync(receiver, log: log, reason: .expired)
            }
            let missed = log.events[(index + 1)...].map(\.frame).filter { !$0.isEmpty }
            receiver.deliver(missed + [own("replying", replyData(log), log: log)], fresh: true)
        }
    }

    /// The stream dropped events: it starts over.
    func resync(_ chat: UUID, token: UUID) {
        queue.async { [self] in
            guard let log = logs[chat], let receiver = log.receivers[token] else { return }
            resync(receiver, log: log, reason: .slowClient)
        }
    }

    private func resync(_ receiver: any ChatEventReceiver, log: Log, reason: ResyncReason) {
        receiver.deliver([own("resync", ["reason": reason.rawValue], log: log), state(of: log)], fresh: true)
    }

    // MARK: - What the chat does

    func update(_ chat: UUID, to frame: ChatEventFrame) {
        queue.async { [self] in
            guard let log = logs[chat] else { return }
            apply(frame, to: log)
        }
    }

    func setSecrets(_ secrets: [String: String], hidesDetails: Bool = false, for chat: UUID) {
        queue.async { [self] in
            if let log = logs[chat] { setSecrets(secrets, hidesDetails: hidesDetails, log: log) }
        }
    }

    private func setSecrets(_ secrets: [String: String], hidesDetails: Bool, log: Log) {
        log.secrets = secrets
        guard log.hidesDetails != hidesDetails else { return }
        log.hidesDetails = hidesDetails
        for index in log.tools.indices { log.tools[index].raw = nil }
    }

    /// The reply is over and its transcript saved.
    func replyEnded(_ reply: ChatEventFrame.Reply, in chat: UUID, _ end: ChatReplyEnd) {
        queue.async { [self] in
            guard let log = logs[chat], reply.id != log.finished else { return }
            if log.reply?.id != reply.id { begin(reply, log: log) }
            finish(log, end)
        }
    }

    /// `changed` are the records to announce, `all` the array they are in.
    func messagesChanged(_ changed: [String], all: String, in chat: UUID) {
        queue.async { [self] in
            guard let log = logs[chat] else { return }
            log.messages = all
            for record in changed { send("message", json: record, log: log) }
        }
    }

    /// What the features show changed. `events` are names and data as JSON,
    /// `fields` as in `join`.
    func fieldsChanged(_ events: [(name: String, json: String)], fields: String, in chat: UUID) {
        queue.async { [self] in
            guard let log = logs[chat] else { return }
            log.fields = fields
            for event in events { send(event.name, json: event.json, log: log) }
        }
    }

    func queueSetAside(at time: String, all: String, in chat: UUID) {
        queue.async { [self] in
            guard let log = logs[chat] else { return }
            (log.messages, log.setAsideAt) = (all, time)
            send("queue_set_aside", ["set_aside_at": time], log: log)
        }
    }

    func chatDeleted(_ chat: UUID) {
        queue.async { [self] in
            guard let log = logs.removeValue(forKey: chat) else { return }
            send("chat_deleted", [:], log: log)
            for receiver in log.receivers.values { receiver.end() }
        }
        streams.withLock { $0[chat]?.closedAt = .distantPast }
    }

    /// Returns once everything handed over so far is done.
    func drain() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }

    // MARK: - Differences

    private func apply(_ frame: ChatEventFrame, to log: Log) {
        if frame.reply?.id != log.reply?.id || (frame.reply == nil) != (log.reply == nil) {
            // Gone without a word (stopped before its run began).
            if let old = log.reply, old.id == nil || old.id != log.finished {
                finish(log, ChatReplyEnd(outcome: old.id == nil ? .done : .stopped))
            }
            if let reply = frame.reply {
                begin(reply, log: log)
            } else {
                clear(log)
                send("replying", replyData(log), log: log)
            }
        } else if let reply = frame.reply, reply.turnId != log.reply?.turnId, reply.turnId != nil {
            log.reply = reply
            send("replying", replyData(log), log: log)
        }
        guard let reply = log.reply, reply.id == nil || reply.id != log.finished else { return }
        for text in frame.texts { write(text, log: log) }
        for tool in frame.tools { show(tool, log: log) }
    }

    private func begin(_ reply: ChatEventFrame.Reply, log: Log) {
        clear(log)
        log.reply = reply
        send("replying", replyData(log), log: log)
    }

    private func clear(_ log: Log) {
        log.reply = nil
        log.textOrder = []
        log.texts = [:]
        log.tools = []
        log.toolIndexes = [:]
    }

    private func finish(_ log: Log, _ end: ChatReplyEnd) {
        // An ending held back as the possible start of a path is no path.
        for id in log.textOrder { put(SyncHostPaths.replyText(log.texts[id]?.raw ?? ""), of: id, log: log) }
        log.finished = log.reply?.id
        send(
            "turn_finished",
            replyIds(log).merging([
                "outcome": end.outcome.rawValue,
                "reason": ChatMessagesAPI.orNull(end.reason?.rawValue),
                "detail": ChatMessagesAPI.orNull(end.detail),
            ]) { id, _ in id },
            log: log
        )
    }

    private func write(_ text: ChatEventFrame.Text, log: Log) {
        if log.texts[text.turnId] == nil {
            guard !text.content.isEmpty else { return }
            log.texts[text.turnId] = SentText()
            log.textOrder.append(text.turnId)
        }
        guard log.texts[text.turnId]?.raw != text.content else { return }
        log.texts[text.turnId]?.raw = text.content
        put(SyncHostPaths.streamableReply(text.content), of: text.turnId, log: log)
    }

    private func put(_ text: String, of turnId: UUID, log: Log) {
        let sent = log.texts[turnId]?.text ?? ""
        guard text != sent else { return }
        log.texts[turnId]?.text = text
        var data: [String: Any] = ["reply_id": ChatMessagesAPI.orNull(log.reply?.id?.uuidString)]
        data["turn_id"] = turnId.uuidString
        // By UTF-16 unit, as the offset is counted: a joined emoji can grow
        // without its earlier text being a prefix by character.
        let (old, new) = (Array(sent.utf16), Array(text.utf16))
        if new.starts(with: old), let delta = String(Array(new[old.count...]), strict: true) {
            data["offset"] = old.count
            data["delta"] = delta
        } else {
            data["offset"] = 0
            data["delta"] = text
            data["replace"] = true
        }
        send("text", data, log: log)
    }

    private func show(_ tool: ChatEventFrame.Tool, log: Log) {
        let index = log.toolIndexes[tool.turnId]?[tool.id]
        if let index, log.tools[index].raw == tool { return }
        func cleaned(_ text: String, _ clean: (String) -> String) -> (text: String, truncated: Bool) {
            // Masked before it is cut, so no secret is left cut in half.
            let masked = log.mask.cut(text, to: Self.maxToolBytes)
            return (clean(masked.text), masked.truncated)
        }
        let isHidden =
            log.hidesDetails && !(tool.arguments.isEmpty && tool.output == nil && tool.changes == nil)
        let arguments =
            isHidden ? (text: "", truncated: true) : cleaned(tool.arguments, SyncHostPaths.relativeToDataFolder)
        let output = isHidden ? nil : tool.output.map { cleaned($0, SyncHostPaths.toolResult) }
        var object: [String: Any] = [
            "reply_id": ChatMessagesAPI.orNull(log.reply?.id?.uuidString),
            "turn_id": tool.turnId.uuidString,
            "id": tool.id,
            "name": tool.name,
            "label": ToolDisplayName.friendly(
                for: tool.name,
                running: tool.status == .running,
                failed: tool.status == .error
            ),
            "status": tool.status.rawValue,
            "arguments": arguments.text.isEmpty ? NSNull() as Any : arguments.text,
            "output": ChatMessagesAPI.orNull(output?.text),
            "truncated": tool.isCut || arguments.truncated || output?.truncated == true,
        ]
        if ChatToolDetailsFeature.isOn { object["duration_ms"] = ChatMessagesAPI.orNull(tool.durationMs) }
        if let changes = tool.changes, !isHidden {
            object["changes"] = changes.map { change in
                var change = change
                change.path = log.mask.mask(change.path)
                let diff = change.diff.map { log.mask.cut($0, to: Self.maxToolBytes) }
                change.diff = diff?.text
                change.truncated = change.truncated || diff?.truncated == true
                return ChatToolDetailsFeature.object(change, maxDiffBytes: Self.maxToolBytes)
            }
        }
        let data = Self.json(object)
        if let index {
            log.tools[index] = (tool, data)
        } else {
            log.toolIndexes[tool.turnId, default: [:]][tool.id] = log.tools.count
            log.tools.append((tool, data))
        }
        send("tool", json: data, log: log)
    }

    /// The tool's data in `state` when newer ones have the details.
    private static func brief(_ tool: ChatEventFrame.Tool?, data: String) -> String {
        guard var object = (try? JSONSerialization.jsonObject(with: Data(data.utf8))) as? [String: Any] else {
            return data
        }
        if let tool, tool.arguments.isEmpty, tool.output == nil, tool.changes == nil { return data }
        (object["arguments"], object["output"], object["truncated"]) = (NSNull(), NSNull(), true)
        object["changes"] = nil
        return json(object)
    }

    // MARK: - Events

    private func replyIds(_ log: Log) -> [String: Any] {
        [
            "reply_id": ChatMessagesAPI.orNull(log.reply?.id?.uuidString),
            "turn_id": ChatMessagesAPI.orNull(log.reply?.turnId?.uuidString),
        ]
    }

    private func isReplying(_ log: Log) -> Bool {
        guard let reply = log.reply else { return false }
        return reply.id == nil || reply.id != log.finished
    }

    private func replyData(_ log: Log) -> [String: Any] {
        guard isReplying(log) else {
            return ["replying": false, "reply_id": NSNull(), "turn_id": NSNull()]
        }
        return replyIds(log).merging(["replying": true]) { id, _ in id }
    }

    /// Everything known now, for one stream.
    private func state(of log: Log) -> String {
        var data = replyData(log)
        data["set_aside_at"] = ChatMessagesAPI.orNull(log.setAsideAt)
        let live = isReplying(log)
        data["text"] =
            live
            ? log.textOrder.map { ["turn_id": $0.uuidString, "text": log.texts[$0]?.text ?? ""] }
            : [[String: String]]()
        let detailed = ChatToolDetailsFeature.isOn ? Self.maxDetailedTools : log.tools.count
        let older = log.tools.dropLast(detailed).map { Self.brief($0.raw, data: $0.data) }
        let tools = live ? (older + log.tools.suffix(detailed).map(\.data)).joined(separator: ",") : ""
        let fields = log.fields.isEmpty ? "" : "," + log.fields
        let json = "\(Self.json(data).dropLast()),\"tools\":[\(tools)],\"messages\":\(log.messages)\(fields)}"
        return own("state", json: json, log: log)
    }

    private func send(_ name: String, _ data: [String: Any], log: Log) {
        send(name, json: Self.json(data), log: log)
    }

    private func send(_ name: String, json: String, log: Log) {
        lastSeq += 1
        let frame = frame(name, json: json)
        remember(Event(seq: lastSeq, frame: frame), log: log)
        for receiver in log.receivers.values { receiver.deliver([frame], fresh: false) }
    }

    /// An event for one stream. Its id still marks a place to resume from.
    private func own(_ name: String, _ data: [String: Any], log: Log) -> String {
        own(name, json: Self.json(data), log: log)
    }

    private func own(_ name: String, json: String, log: Log) -> String {
        lastSeq += 1
        remember(Event(seq: lastSeq, frame: ""), log: log)
        return frame(name, json: json)
    }

    private func frame(_ name: String, json: String) -> String {
        "event: \(name)\nid: \(epoch)-\(lastSeq)\ndata: \(json)\n\n"
    }

    private func remember(_ event: Event, log: Log) {
        log.events.append(event)
        log.bytes += event.frame.utf8.count
        var surplus = 0
        while log.events.count - surplus > Self.maxEvents || log.bytes > Self.maxBytes {
            log.bytes -= log.events[surplus].frame.utf8.count
            surplus += 1
        }
        log.events.removeFirst(surplus)
    }

    static func json(_ object: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: object, options: .osaurusCanonical))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// `json` without its braces, to go into another object.
    static func members(_ object: [String: Any]) -> String { String(json(object).dropFirst().dropLast()) }
}

extension String {
    /// Nil when `units` end or begin inside a character's surrogate pair.
    fileprivate init?(_ units: [UInt16], strict: Bool) {
        guard units.first.map(UTF16.isTrailSurrogate) != true, units.last.map(UTF16.isLeadSurrogate) != true
        else { return nil }
        self = String(decoding: units, as: UTF16.self)
    }
}
