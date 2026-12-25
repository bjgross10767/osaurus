//
//  ComposerShortcutsPanel.swift
//  osaurus
//
//  The compact shortcuts card "?" shows above an empty composer. It never
//  takes focus: typing stays in the message field.
//

import SwiftUI

private struct ComposerQuestionOpenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// A question, approval or secret card is waiting on the user.
    var composerQuestionOpen: Bool {
        get { self[ComposerQuestionOpenKey.self] }
        set { self[ComposerQuestionOpenKey.self] = newValue }
    }
}

extension View {
    /// Hangs the shortcuts card off this view's top edge and closes it when
    /// anything in `context` changes.
    func composerShortcutsCard(isPresented: Binding<Bool>, context: ComposerShortcutsCardContext) -> some View {
        modifier(ComposerShortcutsCardModifier(isPresented: isPresented, context: context))
    }
}

/// The composer state the open card does not outlive.
struct ComposerShortcutsCardContext: Equatable {
    var conversation: UUID?
    var generation: Int
    var attachmentCount: Int
    var questionOpen: Bool
    var locked: Bool
}

private struct ComposerShortcutsCardModifier: ViewModifier {
    @Binding var isPresented: Bool
    let context: ComposerShortcutsCardContext
    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        content
            // A one point anchor: the presenter keeps clicks on its anchor
            // from dismissing, and a click in the field or card should close.
            .overlay(alignment: .top) {
                Color.clear
                    .frame(height: 1)
                    .allowsHitTesting(false)
                    .anchoredCard(
                        isPresented: $isPresented,
                        size: CGSize(width: 0, height: height),
                        alignment: .leading,
                        constrainToWindow: true,
                        takesFocus: false,
                        shadowPadding: 18,
                        gap: 4,
                        accessibilityLabel: L("Keyboard Shortcuts")
                    ) {
                        ComposerShortcutsPanel(
                            onShowAll: {
                                isPresented = false
                                AppDelegate.shared?.showKeyboardShortcuts()
                            },
                            onIdealHeightChange: { ideal in
                                if abs(height - ideal) > 0.5 { height = max(1, ideal) }
                            }
                        )
                    }
            }
            .onChange(of: context) { _, _ in isPresented = false }
    }
}

struct ComposerShortcutsPanel: View {
    let onShowAll: () -> Void
    var onIdealHeightChange: ((CGFloat) -> Void)? = nil

    @Environment(\.theme) private var theme
    @AppStorage(NewChatShortcutSetting.defaultsKey)
    private var cmdNStartsNewChat: Bool = NewChatShortcutSetting.defaultValue

    var body: some View {
        // Scrolls only when the window is too short for the whole card.
        ScrollView(.vertical) {
            content
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    onIdealHeightChange?($0)
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity)
        .pickerCardSurface(elevated: true, assignmentFamily: 25)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            PickerCardHeading(title: L("Keyboard Shortcuts"), assignmentFamily: 25) { EmptyView() }
            // Side by side when the composer is wide enough, else stacked.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: theme.space.s24) {
                    column(ComposerShortcutsTrigger.composerRows)
                    column(commandRows)
                }
                VStack(alignment: .leading, spacing: theme.space.s12) {
                    column(ComposerShortcutsTrigger.composerRows)
                    column(commandRows)
                }
            }
            VStack(alignment: .leading, spacing: theme.space.s4) {
                Text("Commands", bundle: .module)
                    .suggestionTextStyle(.footnote, property: "caption")
                    .suggestionInk("secondary", fallback: theme.text.secondary)
                    .accessibilityAddTraits(.isHeader)
                column(ComposerShortcutsTrigger.slashRows)
            }
            Text("Keep typing to start a message with ?. Press ? or Esc to close.", bundle: .module)
                .suggestionTextStyle(.footnote, property: "caption")
                .suggestionInk("secondary", fallback: theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            PickerCardTextLink(
                title: L("All Keyboard Shortcuts"),
                icon: "arrow.up.right",
                fillsWidth: false,
                assignmentFamily: 25,
                action: onShowAll
            )
        }
        .padding(.horizontal, PickerCardMetrics.padding)
        .padding(.top, theme.space.s14)
        .padding(.bottom, theme.space.s6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var commandRows: [ComposerShortcutsTrigger.Row] {
        ComposerShortcutsTrigger.commandRows(cmdNStartsNewChat: cmdNStartsNewChat)
    }

    private func column(_ rows: [ComposerShortcutsTrigger.Row]) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s4) {
            ForEach(rows) { row in
                HStack(spacing: theme.space.s8) {
                    Text(verbatim: row.title)
                        .suggestionTextStyle(.label, property: "label")
                        .suggestionInk("foreground", fallback: theme.text.primary)
                        .lineLimit(1)
                    Spacer(minLength: theme.space.s8)
                    Text(verbatim: row.keys)
                        .suggestionTextStyle(.label, property: "text")
                        .suggestionInk("secondary", fallback: theme.text.secondary)
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
