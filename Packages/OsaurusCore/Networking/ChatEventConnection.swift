//
//  ChatEventConnection.swift
//  osaurus
//
//  One `GET /chats/{id}/events` stream on its connection's event loop: one
//  write at a time, the rest waiting up to a limit. A client that doesn't
//  keep up loses events and starts over (`resync`); one that takes nothing
//  for a while is disconnected. The hub never waits for either.
//

import Foundation
import NIOCore

final class ChatEventConnection: ChatEventReceiver, @unchecked Sendable {
    /// The most bytes waiting behind a write.
    static let maxPending = 1024 * 1024
    static let heartbeatInterval = TimeAmount.seconds(15)
    static let writeTimeout = TimeAmount.seconds(60)

    struct Transport {
        /// Writes and flushes; the promise ends when the bytes are gone.
        var write: (String, EventLoopPromise<Void>) -> Void
        /// Ends the response.
        var end: () -> Void
        /// Drops the connection.
        var close: () -> Void
        /// Asks the hub to start this stream over.
        var resync: () -> Void
        /// Whether the caller's key is still good.
        var isAllowed: () -> Bool = { true }
    }

    private let loop: any EventLoop
    // Only on `loop` from here on.
    private var transport: Transport?
    private var pending: [String] = []
    private var pendingBytes = 0
    private var isWriting = false
    /// Events were dropped: nothing counts until a fresh start.
    private var lostEvents = false
    private var isEnding = false
    private var heartbeat: Scheduled<Void>?
    private var timeout: Scheduled<Void>?
    private let expiresAt: Date?
    private var expiry: Scheduled<Void>?

    /// `expiresAt`: when the caller's key ends, and the stream with it. On
    /// `loop`.
    init(loop: any EventLoop, transport: Transport, expiresAt: Date? = nil) {
        self.loop = loop
        self.transport = transport
        self.expiresAt = expiresAt
        guard let expiresAt else { return }
        let left = TimeAmount.milliseconds(Int64(max(0, min(expiresAt.timeIntervalSinceNow, 3_153_600_000)) * 1000))
        expiry = loop.scheduleTask(in: left) { self.drop() }
    }

    // MARK: - From the hub

    func deliver(_ frames: [String], fresh: Bool) {
        loop.execute { self.receive(frames, fresh: fresh) }
    }

    func end() {
        loop.execute {
            self.isEnding = true
            self.pump()
        }
    }

    // MARK: - On the loop

    func receive(_ frames: [String], fresh: Bool) {
        guard let transport, !isEnding, fresh || !lostEvents else { return }
        // The key was revoked, or ended while the Mac slept, when the timer
        // stands still: not a word more.
        guard transport.isAllowed(), expiresAt.map({ $0 > Date() }) ?? true else { return drop() }
        lostEvents = false
        let bytes = frames.reduce(0) { $0 + $1.utf8.count }
        if !fresh, pendingBytes + bytes > Self.maxPending {
            (pending, pendingBytes, lostEvents) = ([], 0, true)
            return
        }
        pending += frames
        pendingBytes += bytes
        pump()
    }

    /// The connection is gone: nothing is written or timed any more.
    func stop() {
        heartbeat?.cancel()
        timeout?.cancel()
        expiry?.cancel()
        transport = nil
        pending = []
    }

    private func pump() {
        guard let transport, !isWriting else { return }
        guard !pending.isEmpty else {
            if isEnding {
                stop()
                transport.end()
            } else if lostEvents {
                transport.resync()
            } else {
                scheduleHeartbeat()
            }
            return
        }
        let text = pending.joined()
        (pending, pendingBytes, isWriting) = ([], 0, true)
        heartbeat?.cancel()
        timeout = loop.scheduleTask(in: Self.writeTimeout) { self.drop() }
        let written = loop.makePromise(of: Void.self)
        written.futureResult.whenComplete { result in
            self.timeout?.cancel()
            self.isWriting = false
            if case .failure = result { self.drop() } else { self.pump() }
        }
        transport.write(text, written)
    }

    private func drop() {
        let close = transport?.close
        stop()
        close?()
    }

    private func scheduleHeartbeat() {
        heartbeat?.cancel()
        heartbeat = loop.scheduleTask(in: Self.heartbeatInterval) {
            let at = ChatMetadataListing.formatDate(Date())
            self.receive(["event: heartbeat\ndata: {\"at\":\"\(at)\"}\n\n"], fresh: false)
        }
    }
}
