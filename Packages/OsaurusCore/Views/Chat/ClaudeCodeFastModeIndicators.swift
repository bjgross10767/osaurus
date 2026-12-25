//
//  ClaudeCodeFastModeIndicators.swift
//  osaurus
//
//  Where a Claude Code chat's fast mode shows: the composer chip (click turns
//  it off, as `/fast off` does) and the sidebar row's glyph. Both read the
//  store's in-memory state and follow it as it changes.
//

import SwiftUI

/// What the composer needs to draw the fast mode chip. Delivered through the
/// environment because `FloatingInputCard`'s call site in `ChatView` is
/// already at the type-checker's limit.
struct ComposerFastModeContext: @unchecked Sendable {
    /// The chat's id; nil until the chat has one (fast mode is then off).
    let chatId: UUID?
    /// Runs the same path as typing `/fast off`.
    let turnOff: () -> Void
}

private struct ComposerFastModeKey: EnvironmentKey {
    static let defaultValue: ComposerFastModeContext? = nil
}

extension EnvironmentValues {
    var composerFastMode: ComposerFastModeContext? {
        get { self[ComposerFastModeKey.self] }
        set { self[ComposerFastModeKey.self] = newValue }
    }
}

extension View {
    /// The chat session's values the composer reads from the environment.
    func composerSessionEnvironment(_ session: ChatSession) -> some View {
        environment(\.composerGeneration, session.composerGeneration)
            .environment(
                \.composerQuestionOpen,
                session.promptQueue.current != nil || !session.hostApprovals.isEmpty || !session.hostPrompts.isEmpty
            )
            .environment(
                \.composerFastMode,
                ComposerFastModeContext(
                    chatId: session.sessionId,
                    turnOff: { [weak session] in
                        session?.turnOffClaudeCodeFastMode()
                    }
                )
            )
    }
}

/// "↯ Fast" in the composer's chip row while fast mode is on. Fast mode bills
/// to usage credits, so the chip is warning-tinted and a click turns it off.
struct FastModeComposerChip: View {
    let compact: Bool
    let turnOff: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        Button(action: turnOff) {
            SharedChipContent(spacing: theme.space.s4) {
                Text(verbatim: "↯")
                    .composerChipTextStyle(.caption, weight: 600)
                    .composerChipInk("foreground", fallback: theme.status.warning.foreground)
                if !compact {
                    Text("Fast", bundle: .module)
                        .composerChipTextStyle(.caption, weight: 500)
                        .composerChipInk("foreground", fallback: theme.status.warning.foreground)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .composerChipSurface(invalid: false)
            .background(Capsule().fill(theme.status.warning.background))
        }
        .composerChipButtonStyle()
        .composerChipFocus()
        .pointingHandCursor()
        .help(Text("Fast mode is on: billed to usage credits. Click to turn off.", bundle: .module))
        .accessibilityLabel(Text("Fast mode on", bundle: .module))
        .accessibilityIdentifier("composer.fastModeChip")
    }
}

/// The "↯" next to a sidebar chat's title while fast mode is on for it.
struct FastModeSidebarBadge: View {
    let chatId: UUID

    @Environment(\.theme) private var theme
    @ObservedObject private var store = ClaudeCodeFastModeStore.shared

    var body: some View {
        if store.isEnabled(chatId: chatId) {
            Text(verbatim: "↯")
                .textStyle(.caption, weight: 600)
                .foregroundStyle(theme.status.warning.foreground)
                .help(Text("Fast mode on", bundle: .module))
                .accessibilityLabel(Text("Fast mode on", bundle: .module))
        }
    }
}
