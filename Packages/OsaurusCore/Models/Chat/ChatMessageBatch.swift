//
//  ChatMessageBatch.swift
//  osaurus
//
//  Which of the owner's waiting messages go into a chat together, as one
//  user turn, and what that turn says.
//

import Foundation

enum ChatMessageBatch {
    /// The most UTF-8 bytes of text one turn carries, and so one message.
    static let maxTextBytes = 200_000
    private static let separator = "\n\n"

    /// The first messages of `queued` that fit in one turn: at least one.
    /// It ends where the model or the reasoning changes, before and after a
    /// message that begins with `/` (a command only works alone), and where
    /// the turn would pass the limits of a single message.
    static func next(of queued: [ChatMessageRecord]) -> [ChatMessageRecord] {
        guard let first = queued.first else { return [] }
        var batch = [first]
        guard !isCommand(first) else { return batch }
        var text = self.text(of: batch).utf8.count
        var (count, pictures, bytes) = (first.attachmentCount, first.pictureCount, first.attachmentBytes)
        for record in queued.dropFirst() {
            let added = trimmed(record).utf8.count
            text += added == 0 || text == 0 ? added : added + separator.utf8.count
            count += record.attachmentCount
            pictures += record.pictureCount
            bytes += record.attachmentBytes
            guard record.model == first.model, record.reasoning == first.reasoning, !isCommand(record),
                text <= maxTextBytes, count <= RequestAttachments.maxItems, pictures <= RequestAttachments.maxImages,
                bytes <= RequestAttachments.maxTotalBytes
            else { break }
            batch.append(record)
        }
        return batch
    }

    /// The texts in order with a blank line between them.
    static func text(of batch: [ChatMessageRecord]) -> String { join(batch.map(trimmed)) }

    /// What one turn says for several messages.
    static func join(_ texts: [String]) -> String {
        texts.filter { !$0.isEmpty }.joined(separator: separator)
    }

    private static func trimmed(_ record: ChatMessageRecord) -> String {
        (record.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isCommand(_ record: ChatMessageRecord) -> Bool { trimmed(record).hasPrefix("/") }
}
