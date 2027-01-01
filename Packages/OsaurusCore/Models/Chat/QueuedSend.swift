//
//  QueuedSend.swift
//  osaurus
//
//  A message typed while its chat was busy, and which of the waiting ones go
//  into the chat together, as one user turn. The phone's queue has the same
//  rules (`ChatMessageBatch`).
//

import Foundation
import os

/// Snapshot of a pending user message that was authored while the agent
/// was still streaming. Captured at enqueue time so attachments and the
/// active one-off skill travel with the right turn. The view shows a chip
/// for this; `ChatSession` consumes it either via auto-flush on natural
/// completion or via `sendNowInterrupting()` when the user explicitly
/// interrupts.
struct QueuedSend: Equatable {
    var text: String
    var attachments: [Attachment]
    var oneOffSkillId: UUID?
    var taskIntent: ChatTaskIntent? = nil
    var inferenceSourceOverride: RequestSource? = nil
    var generationControls: ChatTurnGenerationControls? = nil
    /// Called off by a privacy review or a hook: it waits for the person to
    /// send it, and nothing waits for it.
    var isHeld = false
    /// It only goes because something else came for the chat: nobody is known
    /// to be at this Mac for it.
    var isUnattended = false
    /// Typed in the composer on this Mac (`ChatSession.send`).
    var isTyped = false
    /// Back in a chat that was closed, or after a relaunch. It goes once the
    /// person sends something there, never because a run ended or another
    /// message came.
    var waitsForPerson = false
    /// The user turn it was last sent as. When that turn is in the stored
    /// chat, the message is too.
    var sentAs: UUID? = nil
    var id = UUID()
    /// Its place among the others, also after it was taken out and put back.
    var order = QueuedSend.nextOrder()

    private static let counter = OSAllocatedUnfairLock(initialState: 0)

    private static func nextOrder() -> Int {
        counter.withLock { count in
            count += 1
            return count
        }
    }

    /// Whether it is sent without the person asking for it again.
    var goesByItself: Bool { !isHeld && !waitsForPerson }

    // MARK: - Batches

    /// The first messages of `waiting` that go in as one turn: at least one.
    /// It ends where joining would change what a message means or may do, and
    /// where the turn would pass the limits of a single message. `alone`:
    /// those the chat's model can only take on their own.
    static func nextBatch(
        of waiting: [QueuedSend],
        alone: (QueuedSend) -> Bool = { _ in false }
    ) -> [QueuedSend] {
        guard let first = waiting.first else { return [] }
        var batch = [first]
        guard !first.goesAlone, !alone(first) else { return batch }
        for next in waiting.dropFirst() {
            guard !next.goesAlone, !alone(next), next.hasSettings(of: first), fitsOneTurn(batch + [next])
            else { break }
            batch.append(next)
        }
        return batch
    }

    /// The texts in order with a blank line between them.
    static func text(of batch: [QueuedSend]) -> String { ChatMessageBatch.join(batch.map(\.text)) }

    /// A command only works as the start of its own message, and a skill is
    /// for the message it was picked for.
    var goesAlone: Bool {
        oneOffSkillId != nil || text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/")
    }

    private func hasSettings(of other: QueuedSend) -> Bool {
        let sameControls =
            switch (generationControls, other.generationControls) {
            case (nil, nil): true
            case (let mine?, let theirs?): mine.matchesForSteering(theirs)
            default: false
            }
        return sameControls && taskIntent == other.taskIntent
            && inferenceSourceOverride == other.inferenceSourceOverride && isUnattended == other.isUnattended
    }

    private static func fitsOneTurn(_ batch: [QueuedSend]) -> Bool {
        let attachments = batch.flatMap(\.attachments)
        return text(of: batch).utf8.count <= ChatMessageBatch.maxTextBytes
            && attachments.count <= RequestAttachments.maxItems
            && attachments.count(where: \.isImage) <= RequestAttachments.maxImages
            && attachments.reduce(0) { $0 + size(of: $1) } <= RequestAttachments.maxTotalBytes
    }

    private static func size(of attachment: Attachment) -> Int {
        switch attachment.kind {
        case .image(let data), .audio(let data, _, _), .video(let data, _): data.count
        case .document(_, let content, _): content.utf8.count
        case .documentRef(_, _, let size): size
        case .imageRef(_, let size), .audioRef(_, let size, _, _), .videoRef(_, let size, _): size
        }
    }
}

// MARK: - On disk

/// One queued message as `ChatDraftStore` writes it. Files from before the
/// settings were kept hold `key`, `text` and `attachments` only.
struct SavedQueuedSend: Codable {
    let key: String
    private let text: String
    private let attachments: [Attachment]
    private var id: UUID?
    private var skill: UUID?
    private var isHostContinuation: Bool?
    private var taskText: String?
    private var inferenceSource: String?
    private var controls: ChatTurnGenerationControls?
    private var isHeld: Bool?
    private var isUnattended: Bool?
    private var sentAs: UUID?

    init(_ send: QueuedSend, key: String) {
        self.key = key
        text = send.text
        attachments = send.attachments
        id = send.id
        skill = send.oneOffSkillId
        isHostContinuation = send.taskIntent == .hostContinuation ? true : nil
        taskText = send.taskIntent?.userText
        inferenceSource = send.inferenceSourceOverride?.rawValue
        controls = send.generationControls
        isHeld = send.isHeld
        isUnattended = send.isUnattended
        sentAs = send.sentAs
    }

    /// Never `isTyped`: that lifts a chat's lowered trust, and a file can't
    /// vouch for who wrote it.
    var send: QueuedSend {
        QueuedSend(
            // Older files hold it as it stood in the composer.
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            attachments: attachments,
            oneOffSkillId: skill,
            taskIntent: isHostContinuation == true ? .hostContinuation : taskText.map(ChatTaskIntent.init(userText:)),
            inferenceSourceOverride: inferenceSource.flatMap(RequestSource.init(rawValue:)),
            generationControls: controls,
            isHeld: isHeld ?? false,
            isUnattended: isUnattended ?? false,
            sentAs: sentAs,
            id: id ?? UUID()
        )
    }
}
