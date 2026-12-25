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
