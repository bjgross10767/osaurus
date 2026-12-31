// Copyright © 2026 osaurus.

import SwiftUI

/// The trust level of an agent that is about to be made, with a line on what
/// the picked one means. Restricted unless the owner picks another.
struct AgentTrustLevelChoice: View {
    @Binding var level: AgentTrustLevel

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s6) {
            HStack {
                SettingsFieldLabel("Trust Level")
                Spacer(minLength: theme.space.s8)
                SettingsMenuPicker(
                    selection: $level,
                    options: AgentTrustLevel.allCases.map { .init($0, $0.displayName, verbatim: true) }
                )
                .accessibilityLabel(Text("Trust Level", bundle: .module))
            }
            Text(verbatim: AgentTrustLevelSection.explanation(of: level))
                .font(SettingsFont.rowDescription)
                .foregroundColor(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Gives the new agent the picked level. One that can't be saved leaves it
    /// at Restricted, and says so.
    @MainActor
    static func apply(_ level: AgentTrustLevel, to agentId: UUID) {
        guard level != .restricted, !AgentStartPolicy.setLevel(level, for: agentId) else { return }
        _ = ToastManager.shared.error(L("The trust level could not be saved, so the new agent is Restricted."))
    }
}

/// Asks for the copy's level before an agent is duplicated.
struct DuplicateAgentSheet: View {
    let agent: Agent
    let onDuplicate: (AgentTrustLevel) -> Void
    let onCancel: () -> Void

    @Environment(\.theme) private var theme
    @State private var level = AgentTrustLevel.restricted

    var body: some View {
        VStack(spacing: theme.space.s0) {
            SettingsSheetHeader(
                icon: "plus.square.on.square",
                title: "Duplicate Agent",
                subtitle: "The copy has its own trust level.",
                onClose: onCancel
            )
            AgentTrustLevelChoice(level: $level)
                .padding(theme.space.s20)
            SettingsSheetFooter(
                primary: .init(label: "Duplicate") { onDuplicate(level) },
                secondary: .init(label: "Cancel", handler: onCancel)
            )
        }
        .frame(width: SettingsSheetWidth.compact)
        .background(theme.surface.subtle)
    }
}
