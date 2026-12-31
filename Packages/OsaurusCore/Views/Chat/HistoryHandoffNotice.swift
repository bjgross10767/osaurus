//
//  HistoryHandoffNotice.swift
//  osaurus
//
//  The line above the composer that says what the next message carries of the
//  chat's earlier messages, and to whom, with a menu to change it for this
//  switch. Shown only while Claude Code or Pi has not seen some of them.
//

import SwiftUI

struct HistoryHandoffNotice: View {
    @ObservedObject var session: ChatSession

    @Environment(\.theme) private var theme
    @ObservedObject private var store = HistoryHandoffStore.shared
    @ObservedObject private var agents = AgentManager.shared
    @ObservedObject private var runtimes = HarnessRuntimeStore.shared
    @State private var preview: HistoryHandoffPreview?
    /// Goes up when settings change: the default is one of them.
    @State private var settingsRevision = 0

    /// Whatever the preview depends on.
    private struct Key: Equatable {
        let chat: UUID?
        let runtime: HarnessRuntime?
        let turns: Int
        let last: UUID?
        let summary: Bool
        let streaming: Bool
        let store: Int
        let settings: Int
    }

    private var key: Key {
        Key(
            chat: session.sessionId,
            runtime: session.historyDestination,
            turns: session.turns.count,
            last: session.turns.last?.id,
            summary: session.conversationSummary != nil,
            streaming: session.isStreaming,
            store: store.revision,
            settings: settingsRevision
        )
    }

    var body: some View {
        // A stack, not a `Group`: with nothing in it a `Group` is no view at
        // all, and its `task` would never run.
        VStack(spacing: 0) {
            // A chat that continues another, before its first message.
            CarriedHistoryNotice(session: session)
            // The runtime can change a moment before the new preview is in.
            if let preview, let chatId = session.sessionId,
                session.historyDestination.map(HistoryOwner.init) == preview.owner
            {
                HistoryHandoffRow(
                    count: preview.count,
                    runtimeName: preview.runtimeName,
                    mode: store.mode(chatId, owner: preview.owner),
                    choose: { store.choose($0, chatId: chatId, owner: preview.owner) }
                )
            }
        }
        .task(id: key) {
            let next = await session.historyHandoffPreview()
            if !Task.isCancelled, next != preview { preview = next }
        }
        .onReceive(NotificationCenter.default.publisher(for: .appConfigurationChanged)) { _ in settingsRevision += 1 }
        // The Orchestrator's runtime is not on an observed object.
        .onReceive(NotificationCenter.default.publisher(for: .agentUpdated)) { _ in settingsRevision += 1 }
    }
}

struct HistoryHandoffRow: View {
    let count: Int
    /// The harness or agent that gets the messages.
    let runtimeName: String
    let mode: HistoryHandoffMode
    var modes = HistoryHandoffMode.allCases
    /// Why the choice isn't what will be sent.
    var note: String?
    let choose: (HistoryHandoffMode) -> Void

    @Environment(\.theme) private var theme

    static func text(count: Int, mode: HistoryHandoffMode, runtime: String) -> String {
        switch (mode, count) {
        case (.fresh, 1): return String(format: L("1 earlier message won't be sent to %@"), runtime)
        case (.fresh, _): return String(format: L("%1$lld earlier messages won't be sent to %2$@"), count, runtime)
        case (_, 1): return String(format: L("Sending 1 earlier message to %@"), runtime)
        case (.summary, _):
            return String(format: L("Sending a summary of %1$lld earlier messages to %2$@"), count, runtime)
        case (.full, _): return String(format: L("Sending all %1$lld earlier messages to %2$@"), count, runtime)
        }
    }

    var body: some View {
        ComposerNoticeRow(tone: theme.status.info) {
            Image(systemName: "text.bubble")
                .glyphSize(.caption, weight: .semibold)
                .foregroundColor(theme.status.info.foreground)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: Self.text(count: count, mode: mode, runtime: runtimeName))
                    .textStyle(.caption, weight: 500)
                    .foregroundColor(theme.text.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if let note {
                    Text(verbatim: note)
                        .textStyle(.caption)
                        .foregroundColor(theme.status.warning.foreground)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: theme.space.s8)
            Menu {
                Picker(selection: Binding(get: { mode }, set: { choose($0) })) {
                    ForEach(modes, id: \.self) { mode in
                        Text(LocalizedStringKey(mode.title), bundle: .module).tag(mode)
                    }
                } label: {
                    EmptyView()
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Text(LocalizedStringKey(mode.title), bundle: .module)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel(Text("Earlier messages", bundle: .module))
            .accessibilityIdentifier("composer.historyHandoffMenu")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer.historyHandoff")
    }
}
