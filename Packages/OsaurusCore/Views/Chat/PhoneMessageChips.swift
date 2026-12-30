//
//  PhoneMessageChips.swift
//  osaurus
//
//  What the owner's phone left for this chat and the chat doesn't have yet
//  (`ChatMessageQueue`), over the composer beside the messages queued there:
//  each can be read and removed. Shown only once the phone queue is released.
//

import SwiftUI

/// One message waiting over the composer, typed there or sent by the phone.
struct QueuedMessageChip: View {
    @Environment(\.theme) private var theme
    let icon: String
    let label: LocalizedStringKey
    let text: String
    var failed = false
    let removeHelp: String
    var onSendNow: (() -> Void)?
    let onRemove: () -> Void
    @State private var didCopy = false

    var body: some View {
        let colors = failed ? theme.status.warning : theme.status.info
        HStack(spacing: theme.space.s4) {
            Image(systemName: icon)
                .glyphSize(.footnote, weight: .medium)
                .foregroundColor(colors.foreground)
            Text(label, bundle: .module)
                .textStyle(.footnote, weight: 600)
                .foregroundColor(colors.foreground)
            Text(verbatim: Self.preview(of: text))
                .textStyle(.footnote, weight: 500)
                .foregroundColor(theme.text.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            if let copied = Self.copyText(of: text) {
                SettingsIconButton(didCopy ? "checkmark" : "doc.on.doc", help: "Copy", size: .extraExtraSmall) {
                    copy(copied)
                }
            }
            if let onSendNow {
                SettingsIconButton("arrow.up", help: "Send Now", size: .extraExtraSmall) { onSendNow() }
            }
            SettingsIconButton("xmark", help: removeHelp, size: .extraExtraSmall) {
                withAnimation(theme.motion.springAnimation) { onRemove() }
            }
        }
        .padding(.horizontal, theme.space.s10)
        .padding(.vertical, theme.space.s6)
        .background(
            RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous)
                .fill(colors.background)
        )
        .overlay(
            RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous)
                .strokeBorder(colors.border, lineWidth: theme.hairline)
        )
    }

    /// The whole message, not the shortened line the chip shows. Nil when it
    /// has only attachments.
    static func copyText(of text: String) -> String? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        didCopy = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            didCopy = false
        }
    }

    static func preview(of text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return L("Queued attachment") }
        return trimmed.count <= 80 ? trimmed : String(trimmed.prefix(80)) + "\u{2026}"
    }
}

struct PhoneMessageChips: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var queue = ChatMessageQueue.shared
    let chat: UUID
    let inset: CGFloat

    var body: some View {
        let messages = queue.outside(of: chat)
        let unreadable = queue.unreadable(in: chat)
        if unreadable != nil || !messages.isEmpty {
            VStack(alignment: .leading, spacing: theme.space.s4) {
                if let unreadable { notice(unreadable) }
                if messages.count > 4 {
                    ScrollView { chips(messages) }.frame(height: 128)
                } else {
                    chips(messages)
                }
            }
            .padding(.horizontal, inset)
            .padding(.top, inset)
        }
    }

    private func chips(_ messages: [ChatMessageRecord]) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s4) {
            ForEach(messages, id: \.id) { message in
                QueuedMessageChip(
                    icon: "iphone",
                    label: message.isUndelivered ? "Not sent, from your phone:" : "From your phone:",
                    text: message.text ?? "",
                    failed: message.isUndelivered,
                    removeHelp: "Remove this message from your phone",
                    onRemove: { Task { await remove(message) } }
                )
            }
        }
    }

    private func remove(_ message: ChatMessageRecord) async {
        if case .failed = await queue.delete(client: message.clientId, in: chat) {
            ToastManager.shared.errorLocalized("The message could not be removed. Try again.")
        }
    }

    private func notice(_ why: ChatMessageStore.Unreadable) -> some View {
        HStack(spacing: theme.space.s6) {
            Image(systemName: "exclamationmark.triangle")
                .glyphSize(.footnote, weight: .medium)
                .foregroundColor(theme.status.warning.foreground)
            Text(
                "Messages from your phone for this chat can't be read. They are kept, and none is sent.",
                bundle: .module
            )
            .textStyle(.footnote, weight: 500)
            .foregroundColor(theme.text.primary)
            if why == .forGood {
                SettingsIconButton(
                    "xmark",
                    help: "Set them aside, so your phone can send to this chat again",
                    size: .extraExtraSmall
                ) {
                    Task { await queue.setUnreadableAside(in: chat) }
                }
            }
        }
    }
}

/// The same notice for all chats at once, beside the access keys in Settings:
/// a chat that is not on this Mac any more has no place of its own to show it.
struct UnreadablePhoneMessages: View {
    @ObservedObject private var queue = ChatMessageQueue.shared

    var body: some View {
        let chats = queue.unreadableChats
        if queue.isKeyBlocked {
            SettingsCallout(
                icon: "exclamationmark.triangle.fill",
                title: "Your phone can't send messages to this Mac's chats",
                message: String(
                    format: L(
                        "macOS doesn't let Osaurus read the key that protects them. Unlock your keychain, or open the item %@ in Keychain Access and allow Osaurus to use it. Messages already here are kept."
                    ),
                    OsaurusKeychainServices.chatMessages
                ),
                verbatimMessage: true,
                tone: .warning
            )
        }
        if !chats.isEmpty {
            SettingsCallout(
                icon: "exclamationmark.triangle.fill",
                title: "Some messages from your phone can't be read",
                message: "They are kept, and none is sent. Your phone can't send to these chats.",
                tone: .warning
            ) {
                ForEach(chats, id: \.self) { chat in row(chat) }
            }
        }
    }

    private func row(_ chat: UUID) -> some View {
        HStack {
            Text(verbatim: ChatSessionsManager.shared.session(for: chat)?.title ?? L("A chat that is not on this Mac"))
                .lineLimit(1)
            Spacer()
            if queue.unreadable(in: chat) == .forGood {
                SettingsButton(.secondary, "Set Aside", size: .compact) {
                    Task { await queue.setUnreadableAside(in: chat) }
                }
            } else {
                Text("macOS doesn't give Osaurus their key now. It keeps trying.", bundle: .module)
            }
        }
        .textStyle(.footnote)
    }
}
