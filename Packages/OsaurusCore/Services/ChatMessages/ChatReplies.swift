//
//  ChatReplies.swift
//  osaurus
//
//  Whether a chat is replying, which reply it is, and how to stop it,
//  however the reply began: a window, a dispatch, the phone's `/run`, a
//  queued message, a relay message, another device.
//

import Foundation

@MainActor
enum ChatReplies {
    struct Reply {
        /// Nil when another device writes it, which this Mac can't stop.
        var id: UUID?
        /// The user turn it answers, when known.
        var turnId: UUID?
        /// The session writing it here.
        var session: ChatSession?
        var stop: (@MainActor () -> Void)?
    }

    /// Every live copy of the chat: open windows and tabs, a shared registry
    /// instance and a background run's.
    static func sessions(of chat: UUID) -> [ChatSession] {
        let windows = ChatWindowManager.shared
        var seen = Set<ObjectIdentifier>()
        return
            ([
                windows.session(forSessionId: chat), LiveChatSessionRegistry.shared.registeredSession(for: chat),
                task(of: chat)?.chatSession,
            ].compactMap { $0 } + windows.sessions(forSessionId: chat))
            .filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    private static func task(of chat: UUID) -> BackgroundTaskState? {
        guard let manager = BackgroundTaskManager.sharedIfInitialized else { return nil }
        let task = manager.backgroundTasks[chat] ?? manager.liveTask(forSessionId: chat)
        return task?.status.isActive == true ? task : nil
    }

    static func current(in chat: UUID) -> Reply? {
        let task = task(of: chat)
        let sessions = sessions(of: chat)
        if let session = sessions.first(where: { $0.hasRunUnderWay || $0.isStreaming }) {
            return Reply(id: session.replyId, turnId: session.replyTurnId, session: session) {
                if let task, task.chatSession === session, task.status != .waitingForInput {
                    BackgroundTaskManager.shared.cancelTask(task.id)
                } else {
                    session.stop()
                }
            }
        }
        // A run being prepared, or one served for a teammate. A phone message
        // on its way in is still a queued message.
        if let task, task.status != .waitingForInput, task.executionContext?.hostTurn?.isClaimed != false {
            return Reply(id: task.replyId, turnId: nil, session: task.chatSession) {
                BackgroundTaskManager.shared.cancelTask(task.id)
            }
        }
        if let run = RemoteSessionContinuation.phoneReply(in: chat) {
            return Reply(id: run.id) { RemoteSessionContinuation.stopPhoneReply(in: chat, id: run.id) }
        }
        return sessions.contains { $0.isWaitingOnHost || $0.remoteReply != nil } ? Reply() : nil
    }

    struct StopResult: Equatable {
        var stopped = false
        /// The reply stopped, or the one running instead of the one named.
        var replyId: UUID?
        var stale = false
    }

    /// Stops the chat's reply. With `replyId`, only that one: the check and
    /// the stop are one step, so the next reply can't be hit. Whatever waits
    /// for the chat is then offered to it as after any reply.
    static func stop(in chat: UUID, replyId: UUID? = nil) -> StopResult {
        guard let reply = current(in: chat) else { return StopResult(stale: replyId != nil) }
        if let replyId, replyId != reply.id { return StopResult(replyId: reply.id, stale: true) }
        guard let stop = reply.stop else { return StopResult() }
        stop()
        return StopResult(stopped: true, replyId: reply.id)
    }

    /// What `GET /chats` says of every chat.
    struct Listing {
        /// The chats replying now, with the reply's id when it has one.
        var replies: [UUID: UUID?] = [:]

        /// For a caller who may read chats: nil while the queue isn't released.
        @MainActor
        static func shown() -> Listing? { ChatMessagesAPI.isAvailable ? current() : nil }

        @MainActor
        static func current() -> Listing {
            var chats = Set(ChatWindowManager.shared.allLiveTabSessions.compactMap(\.sessionId))
            chats.formUnion(LiveChatSessionRegistry.shared.sessionIds)
            chats.formUnion(RemoteSessionContinuation.phoneReplyingChats)
            for (id, task) in BackgroundTaskManager.sharedIfInitialized?.backgroundTasks ?? [:]
            where task.status.isActive {
                chats.insert(task.chatSession?.sessionId ?? id)
            }
            var listing = Listing()
            for chat in chats {
                if let reply = ChatReplies.current(in: chat) { listing.replies.updateValue(reply.id, forKey: chat) }
            }
            return listing
        }

        /// The `replying` and `reply_id` fields.
        func fields(for chat: UUID) -> [String: Any] {
            let reply = replies[chat]
            return ["replying": reply != nil, "reply_id": reply.flatMap { $0 }.map(\.uuidString) as Any? ?? NSNull()]
        }
    }
}
