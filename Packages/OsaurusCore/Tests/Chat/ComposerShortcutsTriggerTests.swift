//
//  ComposerShortcutsTriggerTests.swift
//  osaurusTests
//
//  "?" in an empty composer: when the shortcuts card opens, closes and types
//  the held "?", what it lists, and that only keyboard typing reaches it.
//

import AppKit
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ComposerShortcutsTriggerTests {
    private typealias Trigger = ComposerShortcutsTrigger

    @Test func questionMarkOpensOnAnEmptyComposer() {
        #expect(Trigger.action(typed: "?", context: .init()) == .open)
    }

    @Test func questionMarkIsTextOtherwise() {
        let blocked: [Trigger.Context] = [
            .init(isDraftEmpty: false),
            .init(hasAttachments: true),
            .init(isComposing: true),
            .init(hasCompetingPopup: true),
        ]
        for context in blocked {
            #expect(Trigger.action(typed: "?", context: context) == .passThrough)
        }
        #expect(Trigger.action(typed: "a", context: .init()) == .passThrough)
        #expect(Trigger.action(typed: "??", context: .init()) == .passThrough)
        #expect(Trigger.action(typed: "", context: .init()) == .passThrough)
    }

    @Test func openCardClosesOnQuestionMarkAndKeepsItForOtherText() {
        let open = Trigger.Context(isPanelOpen: true)
        #expect(Trigger.action(typed: "?", context: open) == .close)
        #expect(Trigger.action(typed: "w", context: open) == .closeAndInsert("?w"))
        #expect(Trigger.action(typed: "/", context: open) == .closeAndInsert("?/"))
        #expect(Trigger.action(typed: " ", context: open) == .closeAndInsert("? "))
        // An input method starting to compose: the "?" goes in first.
        #expect(Trigger.action(typed: "", context: open) == .closeAndInsert("?"))
    }

    @Test func cardListsComposerTriggersAndChatCommands() {
        #expect(Trigger.composerRows.map(\.id) == ["commands", "files", "send", "newline", "history", "escape"])
        #expect(Trigger.composerRows.map(\.keys) == ["/", "@", "↩", "⇧↩", "↑ ↓", "⎋"])

        let rows = Trigger.commandRows(cmdNStartsNewChat: true)
        #expect(
            rows.map(\.id) == [
                "newChat", "newTab", "searchChats", "find", "focusMessageField", "stopGenerating",
                "nextAgent", "previousAgent", "toggleVoiceDetection",
            ])
        #expect(rows.first?.keys == "⌘N")
        // New Chat has no key when ⌘N opens a window, so it is not listed.
        #expect(Trigger.commandRows(cmdNStartsNewChat: false).first?.id == "newTab")
    }

    // MARK: - Text view wiring

    private func makeTextView(panelOpen: Bool = false) -> (NSWindow, CustomNSTextView, () -> Bool) {
        let textView = CustomNSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
            styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(textView)
        window.makeFirstResponder(textView)
        var isOpen = panelOpen
        textView.onTypedText = { [weak textView] typed in
            let action = Trigger.action(
                typed: typed,
                context: .init(isPanelOpen: isOpen, isDraftEmpty: textView?.string.isEmpty == true))
            if action == .open { isOpen = true } else if action != .passThrough { isOpen = false }
            return action
        }
        return (window, textView, { isOpen })
    }

    private func type(_ characters: String, into textView: CustomNSTextView) {
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: textView.window?.windowNumber ?? 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0)
        if let event { textView.keyDown(with: event) }
    }

    @Test func typedQuestionMarkIsHeldThenTypedWithTheNextCharacter() {
        let (window, textView, isOpen) = makeTextView()
        defer { window.close() }
        type("?", into: textView)
        #expect(textView.string.isEmpty)
        #expect(isOpen())
        type("w", into: textView)
        #expect(textView.string == "?w")
        #expect(!isOpen())
        type("?", into: textView)
        #expect(textView.string == "?w?")
    }

    @Test func secondQuestionMarkClosesWithoutInserting() {
        let (window, textView, isOpen) = makeTextView()
        defer { window.close() }
        type("?", into: textView)
        type("?", into: textView)
        #expect(textView.string.isEmpty)
        #expect(!isOpen())
    }

    @Test func pasteAndProgrammaticInsertsAreNeverIntercepted() {
        let (window, textView, isOpen) = makeTextView()
        defer { window.close() }
        textView.insertText("?", replacementRange: NSRange(location: 0, length: 0))
        #expect(textView.string == "?")
        #expect(!isOpen())
    }
}
