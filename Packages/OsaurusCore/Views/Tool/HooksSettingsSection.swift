//
//  HooksSettingsSection.swift
//  osaurus
//
//  Tools & MCP → All Tools → Hooks: the Run Hooks switch, where the hooks
//  file lives, and every entry in it that Osaurus had to skip. The file is
//  edited by hand (docs/HOOKS.md); Osaurus only reads it.
//

import AppKit
import SwiftUI

struct HooksSettingsSection: View {
    /// Read by `HookService` on every event.
    @AppStorage(HookSettings.enabledDefaultsKey)
    private var hooksEnabled: Bool = false

    @State private var configuration = HookConfiguration.empty
    @State private var fileExists = false

    private var fileURL: URL { HookService.defaultConfigURL() }

    var body: some View {
        SettingsGroup {
            SettingsToggle(
                title: "Run Hooks",
                description:
                    "Run your own shell commands before and after tool calls, when you send a message, and when a turn ends. Hooks are read from hooks.json and work like Claude Code hooks.",
                anchorId: "tools.hooks",
                isOn: $hooksEnabled
            )
            SettingsRow(
                title: "Hooks File",
                description: statusText,
                anchorId: "tools.hooks.file"
            ) {
                HStack {
                    SettingsIconButton("arrow.clockwise", help: "Reload", size: .compact) { reload() }
                    SettingsButton(.secondary, "Show in Finder", size: .compact) { reveal() }
                }
            }
            ForEach(configuration.warnings) { warning in
                SettingsFindingRow(severity: .warning, title: warning.message, code: warning.location)
            }
        }
        .onAppear { reload() }
    }

    private var statusText: String {
        guard fileExists else {
            return L("No hooks file yet. Create ~/.osaurus/config/hooks.json to add hooks.")
        }
        let count = configuration.handlerCount
        return L("Hooks loaded from ~/.osaurus/config/hooks.json: \(count).")
    }

    private func reload() {
        fileExists = FileManager.default.fileExists(atPath: fileURL.path)
        configuration = HookService.configuration(at: fileURL)
    }

    private func reveal() {
        if fileExists {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        } else {
            let folder = fileURL.deletingLastPathComponent()
            OsaurusPaths.ensureExistsSilent(folder)
            NSWorkspace.shared.open(folder)
        }
    }
}
