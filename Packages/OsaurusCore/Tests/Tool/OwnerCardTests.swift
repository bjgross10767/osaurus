// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

/// Suites that raise and answer cards on the one shared prompt service: they
/// never run at the same time.
@Suite(.serialized)
enum OwnerCardSuites {}

extension OwnerCardSuites {
    /// The card only a person at this Mac's panel may allow.
    @Suite(.serialized)
    @MainActor
    struct OwnerCardTests {
        private static let card = ToolPermissionPromptService.OwnerCard(
            title: "Title",
            subtitle: "Subtitle",
            summary: "Summary",
            detail: "The full text"
        )

        private func raise(
            timeout: Duration? = nil,
            bind: (@escaping () -> Task<ToolPermissionPromptService.OwnerCardAnswer, Never>)
                -> Task<ToolPermissionPromptService.OwnerCardAnswer, Never> = { $0() }
        ) async throws -> (id: UUID, task: Task<ToolPermissionPromptService.OwnerCardAnswer, Never>) {
            let presenter: ToolPermissionPromptService.TestPresenter = { _, _, _ in }
            let task = ToolPermissionPromptService.$presentationOverrideForTests.withValue(presenter) {
                bind {
                    Task { @MainActor in
                        await ToolPermissionPromptService.requestOwnerCard(
                            Self.card,
                            toolName: "owner_card_probe",
                            timeout: timeout
                        )
                    }
                }
            }
            for _ in 0 ..< 400 where ToolPermissionPromptService.presentedPromptIDForTesting == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
            return (try #require(ToolPermissionPromptService.presentedPromptIDForTesting), task)
        }

        private func isolated(_ body: @MainActor () async throws -> Void) async rethrows {
            ToolPermissionPromptService.resetForTesting()
            defer { ToolPermissionPromptService.resetForTesting() }
            try await body()
        }

        @Test func hiddenCharactersAreWrittenOut() {
            let shown = ToolPermissionPromptService.OwnerCard(
                title: "a\u{200B}b",
                subtitle: "s",
                summary: "x\u{00A0}\u{2066}y",
                detail: "rm \u{202E}txt.exe\u{E0041}\r\n\tline\u{3164}\u{FE0F} é 日本 ❤️"
            ).presentation(toolName: "t")
            #expect(shown.title == "a⟨U+200B⟩b")
            #expect(shown.summary == "x\u{00A0}⟨U+2066⟩y")
            #expect(
                shown.fullDetail
                    == "rm ⟨U+202E⟩txt.exe⟨U+E0041⟩⟨U+000D⟩\n\tline⟨U+3164⟩⟨U+FE0F⟩ é 日本 ❤️"
            )
        }

        @Test func thePanelAnswers() async throws {
            try await isolated {
                let allowed = try await raise()
                let shown = try #require(ToolPermissionPromptService.presentedPresentationForTesting)
                #expect(shown.fullDetail == "The full text")
                #expect(shown.showsFullDetail)
                ToolPermissionPromptService.resolveForTesting(id: allowed.id, outcome: .allowOnce)
                #expect(await allowed.task.value == .allowed)

                let denied = try await raise()
                ToolPermissionPromptService.resolveForTesting(id: denied.id, outcome: .denied)
                #expect(await denied.task.value == .denied)
            }
        }

        @Test func noOtherRouteCanAllowOrSeeIt() async throws {
            try await isolated {
                // Raised from the contexts that hand ordinary cards elsewhere or skip them.
                let (id, task) = try await raise { make in
                    ChatExecutionContext.$terminalReviewerSession.withValue("term") {
                        ChatExecutionContext.$hasRemoteReviewer.withValue(true) {
                            ChatExecutionContext.$syncReviewerScope.withValue("scope") {
                                ChatExecutionContext.$autoApproveToolPrompts.withValue(true) { make() }
                            }
                        }
                    }
                }
                #expect(ToolPermissionPromptService.ownerPrompts.isEmpty)
                #expect(ToolPermissionPromptService.terminalPrompts(session: "term").isEmpty)
                #expect(ToolPermissionPromptService.syncedPrompts(scope: "scope").isEmpty)
                let answerer = ToolPermissionPromptService.OwnerAnswerer(keyId: "key", transport: .loopback)
                #expect(
                    ToolPermissionPromptService.resolveFromOwnerAPI(id: id, outcome: .allowOnce, answeredBy: answerer)
                        == nil
                )
                #expect(!ToolPermissionPromptService.resolveFromTerminal(id: id, session: "term", outcome: .allowOnce))
                #expect(
                    !ToolPermissionPromptService.resolveFromSyncedDevice(id: id, scope: "scope", outcome: .allowOnce)
                )
                for surface in [AttentionSurface.phone, .push, .desktop, .api] {
                    #expect(
                        !AttentionCenter.shared.resolve(
                            id: id,
                            with: AttentionResolution(outcome: .approved, surface: surface)
                        )
                    )
                }
                #expect(ToolPermissionPromptService.presentedPromptIDForTesting == id)
                // Even a grant the center would take from inside the app is no Allow.
                AttentionCenter.shared.resolve(id: id, with: AttentionResolution(outcome: .approved, surface: .inline))
                #expect(await task.value == .unanswered)
            }
        }

        @Test func aTimeoutOrACancelledCallerIsNoAnswer() async throws {
            try await isolated {
                let timed = try await raise(timeout: .milliseconds(50))
                #expect(await timed.task.value == .unanswered)
                #expect(ToolPermissionPromptService.presentedPromptIDForTesting == nil)

                let cancelled = try await raise()
                cancelled.task.cancel()
                #expect(await cancelled.task.value == .unanswered)
            }
        }

        @Test func aProcessWithNobodyToAskRefuses() async {
            #expect(await ToolPermissionPromptService.requestOwnerCard(Self.card, toolName: "probe") == .unanswered)
            #expect(
                await ConfigApprovalService.requestOwnerApproval(source: "x", changes: "y", risks: ["z"]) == .timedOut
            )
        }
    }
}
