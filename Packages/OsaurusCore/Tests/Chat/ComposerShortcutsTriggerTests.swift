//
//  ComposerShortcutsTriggerTests.swift
//  osaurusTests
//
//  "?" in an empty composer: when the shortcuts card opens, closes and types
//  the held "?", what it lists, and that only keyboard typing reaches it.
//

import AppKit
import SwiftUI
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
        #expect(Trigger.action(typed: Trigger.backspace, context: open) == .close)
        #expect(Trigger.action(typed: Trigger.backspace, context: .init()) == .passThrough)
        // An input method starting to compose: the "?" goes in first.
        #expect(Trigger.action(typed: "", context: open) == .closeAndInsert("?"))
    }

    @Test func cardListsEveryBuiltInSlashCommand() {
        #expect(Trigger.slashRows.map(\.keys) == SlashCommand.builtIns.map { "/\($0.name)" })
        #expect(Trigger.slashRows.allSatisfy { !$0.title.isEmpty })
    }

    @Test func cardListsComposerTriggersAndChatCommands() {
        #expect(Trigger.composerRows.map(\.id) == ["commands", "files", "send", "newline", "history", "escape"])
        #expect(Trigger.composerRows.map(\.keys) == ["/", "@", "↩", "⇧↩", "↑ ↓", "⎋"])

        let rows = Trigger.commandRows(cmdNStartsNewChat: true)
        #expect(
            rows.map(\.id) == [
                "newChat", "newTab", "searchChats", "find", "focusMessageField", "stopGenerating",
                "nextAgent", "previousAgent", "toggleVoiceDetection",
            ]
        )
        #expect(rows.first?.keys == "⌘N")
        // New Chat has no key when ⌘N opens a window, so it is not listed.
        #expect(Trigger.commandRows(cmdNStartsNewChat: false).first?.id == "newTab")
    }

    // MARK: - Text view wiring

    private func makeTextView(panelOpen: Bool = false) -> (NSWindow, CustomNSTextView, () -> Bool) {
        let textView = CustomNSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(textView)
        window.makeFirstResponder(textView)
        var isOpen = panelOpen
        textView.onTypedText = { [weak textView] typed in
            let action = Trigger.action(
                typed: typed,
                context: .init(isPanelOpen: isOpen, isDraftEmpty: textView?.string.isEmpty == true)
            )
            if action == .open { isOpen = true } else if action != .passThrough { isOpen = false }
            return action
        }
        return (window, textView, { isOpen })
    }

    private func type(_ characters: String, keyCode: UInt16 = 0, into textView: CustomNSTextView) {
        let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: textView.window?.windowNumber ?? 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )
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

    @Test func markedTextAndItsCommitArriveUntouched() {
        let (window, textView, isOpen) = makeTextView()
        defer { window.close() }
        let unset = NSRange(location: NSNotFound, length: 0)
        textView.setMarkedText("?", selectedRange: NSRange(location: 1, length: 0), replacementRange: unset)
        #expect(textView.hasMarkedText())
        textView.insertText("?", replacementRange: unset)
        #expect(!textView.hasMarkedText())
        #expect(textView.string == "?")
        #expect(!isOpen())
    }

    @Test func pasteAndProgrammaticInsertsAreNeverIntercepted() {
        let (window, textView, isOpen) = makeTextView()
        defer { window.close() }
        textView.insertText("?", replacementRange: NSRange(location: 0, length: 0))
        #expect(textView.string == "?")
        #expect(!isOpen())
    }

    // MARK: - In the composer, while a reply runs with a message queued

    private func withBusyComposer(_ body: (CustomNSTextView) async throws -> Void) async throws {
        let host = NSHostingView(rootView: BusyComposer())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 420),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        try await settle(window)
        let textView = try #require(Self.composerTextView(in: host))
        window.makeFirstResponder(textView)
        try await body(textView)
    }

    /// Lets the composer's state reach the text view.
    private func settle(_ window: NSWindow?) async throws {
        window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    private static func composerTextView(in view: NSView) -> CustomNSTextView? {
        (view as? CustomNSTextView) ?? view.subviews.lazy.compactMap { composerTextView(in: $0) }.first
    }

    @Test func busyComposerHoldsTheQuestionMarkAndTypesItWithTheNextCharacter() async throws {
        try await withBusyComposer { textView in
            type("?", into: textView)
            try await settle(textView.window)
            #expect(textView.string.isEmpty)
            type("w", into: textView)
            try await settle(textView.window)
            #expect(textView.string == "?w")
        }
    }

    @Test func escapeAndDeleteCloseTheCardWithoutTypingAnything() async throws {
        let keys: [(String, UInt16)] = [("\u{1B}", 53), ("\u{7F}", 51)]
        for (characters, keyCode) in keys {
            try await withBusyComposer { textView in
                type("?", into: textView)
                try await settle(textView.window)
                type(characters, keyCode: keyCode, into: textView)
                try await settle(textView.window)
                #expect(textView.string.isEmpty)
                type("w", into: textView)
                #expect(textView.string == "w")
            }
        }
    }

    @Test func textArrivingAnotherWayClosesTheCard() async throws {
        try await withBusyComposer { textView in
            type("?", into: textView)
            try await settle(textView.window)
            // Outside a key press, like dictation.
            textView.insertText("abc", replacementRange: NSRange(location: 0, length: 0))
            try await settle(textView.window)
            type("w", into: textView)
            #expect(textView.string == "abcw")
        }
    }
}

private struct BusyComposer: View {
    @State private var text = ""

    var body: some View {
        FloatingInputCard(
            text: $text,
            selectedModel: .constant(nil),
            pendingAttachments: .constant([]),
            isContinuousVoiceMode: .constant(false),
            voiceInputState: .constant(.idle),
            showVoiceOverlay: .constant(false),
            pickerItems: [],
            activeModelOptions: .constant([:]),
            isStreaming: true,
            supportsImages: false,
            estimatedContextTokens: 0,
            onSend: { _ in },
            onStop: {},
            queuedSends: [QueuedSend(text: "waiting", attachments: [])]
        )
        .frame(width: 720, height: 420)
    }
}
