//
//  ComposerShortcutsTrigger.swift
//  osaurus
//
//  "?" in an empty composer toggles the shortcuts panel: the rules for when
//  it opens, closes and types the "?" after all, and what the panel lists.
//

import Foundation

enum ComposerShortcutsTrigger {
    enum Action: Equatable {
        /// Insert what was typed, as usual.
        case passThrough
        /// Show the panel; insert nothing.
        case open
        /// Hide the panel; insert nothing.
        case close
        /// Hide the panel and insert this in place of what was typed.
        case closeAndInsert(String)
    }

    struct Context: Equatable {
        var isPanelOpen = false
        var isDraftEmpty = true
        var hasAttachments = false
        /// An input method holds marked (uncommitted) text.
        var isComposing = false
        /// Slash commands, "@" files, another card or a question is up.
        var hasCompetingPopup = false
    }

    /// Stands for the Delete key in `action(typed:context:)`.
    static let backspace = "\u{8}"

    /// What one keystroke's text does. `typed` is empty when an input method
    /// starts composing. Only typed text comes through here, never a paste.
    static func action(typed: String, context: Context) -> Action {
        if context.isPanelOpen {
            // The "?" that opened the panel was held back. Any other character
            // brings it along, so a message can still start with "?".
            // Delete takes it back, as if it had been typed.
            return typed == "?" || typed == backspace ? .close : .closeAndInsert("?" + typed)
        }
        guard typed == "?", context.isDraftEmpty, !context.hasAttachments,
            !context.isComposing, !context.hasCompetingPopup
        else { return .passThrough }
        return .open
    }

    struct Row: Identifiable, Equatable {
        let id: String
        let title: String
        let keys: String
    }

    /// The composer's own triggers and keys.
    static var composerRows: [Row] {
        let reference = KeyboardShortcutReference.all
        return ["commands", "files", "send", "newline", "history", "escape"].compactMap { id in
            reference.first { $0.id == id }.map { Row(id: $0.id, title: $0.title, keys: $0.keys) }
        }
    }

    /// The built-in slash commands. Skills and custom commands are left to "/".
    static var slashRows: [Row] {
        SlashCommand.builtIns.map { Row(id: $0.name, title: $0.description, keys: "/\($0.name)") }
    }

    /// Menu commands used while chatting. A command without a key is left out.
    static func commandRows(cmdNStartsNewChat: Bool) -> [Row] {
        let commands: [AppShortcut] = [
            .newChat, .newTab, .searchChats, .find, .focusMessageField, .stopGenerating,
            .nextAgent, .previousAgent, .toggleVoiceDetection,
        ]
        return commands.compactMap { command in
            command.displayString(cmdNStartsNewChat: cmdNStartsNewChat).map {
                Row(id: command.id, title: command.title, keys: $0)
            }
        }
    }
}
