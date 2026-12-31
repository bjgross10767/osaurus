// Copyright © 2026 osaurus.

import SwiftUI

/// The Trust section of a custom agent's General tab: which other agents it
/// may start. The only place that sets a level.
struct AgentTrustLevelSection: View {
    let agentId: UUID
    let runtime: AgentRuntime
    /// Claude Code's Allow shell commands.
    let allowsShell: Bool
    let onSave: () -> Void

    @Environment(\.theme) private var theme
    @State private var level: AgentTrustLevel?
    @State private var saveFailed = false

    private var current: AgentTrustLevel { level ?? AgentTrustStore.shared.level(asCaller: agentId) }

    /// A shell as the Mac's own user reaches the settings themselves.
    private var hasOwnShell: Bool {
        guard let id = runtime.harnessId else { return false }
        return HarnessRuntimeStore.shared.runtimes.first { $0.id == id }?.kind != .claudeCode || allowsShell
    }

    var body: some View {
        SettingsSection(title: "Trust") {
            SettingsRow(title: "Trust Level", anchorId: "agents.trustLevel") {
                VStack(alignment: .leading, spacing: theme.space.s6) {
                    Text(Self.explanation(of: current))
                    if current != .full, hasOwnShell {
                        Text(
                            "This agent can run commands as you on this Mac, so a lower level guides it but can't confine it.",
                            bundle: .module
                        )
                        .foregroundStyle(theme.status.warning.foreground)
                    }
                    if AgentTrustStore.shared.isLevelLost(of: agentId) {
                        Text(
                            "The saved trust level was lost. Until you choose one, this agent acts as Restricted and others need your approval to start it.",
                            bundle: .module
                        )
                        .foregroundStyle(theme.status.warning.foreground)
                    }
                    if saveFailed {
                        Text("The level could not be saved. It is unchanged.", bundle: .module)
                            .foregroundStyle(theme.status.warning.foreground)
                    }
                }
            } trailing: {
                SettingsMenuPicker(
                    selection: Binding(get: { current }, set: { set($0) }),
                    options: AgentTrustLevel.allCases.map { .init($0, $0.displayName, verbatim: true) }
                )
                .accessibilityLabel(Text("Trust Level", bundle: .module))
            }
            if current != .full, !madeAutomations.isEmpty {
                SettingsLinkRow(
                    title: "Automations This Agent Made",
                    description: Self.automationsNote(names: madeAutomations.map(\.name)),
                    actionTitle: "Open"
                ) {
                    ManagementStateManager.shared.selectedTab = .automations
                }
            }
        }
    }

    private var madeAutomations: [OsaurusEvent] {
        let ids = AgentTrustStore.shared.automations(madeBy: agentId)
        return EventManager.shared.events.filter { ids.contains($0.id) }
    }

    /// Lowering an agent leaves its automations alone, so this names them.
    static func automationsNote(names: [String]) -> String {
        let list = names.prefix(5).map(ChatRelayFormatter.displayTitle).joined(separator: ", ")
        return L(
            "This agent made or changed \(names.count): \(list). They keep the trust level they were made with, so check whether you still want them."
        )
    }

    static func explanation(of level: AgentTrustLevel) -> String {
        switch level {
        case .restricted:
            return L(
                "May start and message only Restricted agents. For any other agent, you are asked for each message."
            )
        case .standard:
            return L(
                "May start and message Restricted and Standard agents. For a Full agent, you are asked for each message."
            )
        case .full: return L("May start and message every agent without asking.")
        }
    }

    private func set(_ new: AgentTrustLevel) {
        guard new != current || AgentTrustStore.shared.isLevelLost(of: agentId) else { return }
        saveFailed = !AgentTrustStore.shared.setLevel(new, for: agentId)
        level = AgentTrustStore.shared.level(asCaller: agentId)
        if !saveFailed { onSave() }
    }
}
