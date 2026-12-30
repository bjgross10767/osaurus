import AppKit
import Testing

@testable import OsaurusCore

struct DockWindowListTests {
    private func window(
        _ title: String,
        agent: String? = "Osaurus",
        opened: Double = 0,
        onScreen: Bool = true
    ) -> DockWindowList.Window {
        .init(
            id: UUID(),
            title: title,
            agentName: agent,
            createdAt: Date(timeIntervalSince1970: opened),
            isOnScreen: onScreen
        )
    }

    @Test
    func keepsTheOrder_andMarksOnlyTheFrontWindow() {
        let windows = [window("Trip"), window("Taxes"), window("Recipes")]
        let items = DockWindowList.items(for: windows)
        #expect(items.map(\.id) == windows.map(\.id))
        #expect(items.map(\.title) == ["Trip", "Taxes", "Recipes"])
        #expect(items.map(\.isFront) == [true, false, false])
    }

    @Test
    func minimizedAndHiddenWindowsAreListed_butNeverMarked() {
        let items = DockWindowList.items(for: [
            window("Trip", onScreen: false), window("Taxes"), window("Recipes", onScreen: false),
        ])
        #expect(items.map(\.title) == ["Trip", "Taxes", "Recipes"])
        #expect(items.map(\.isFront) == [false, true, false])
        #expect(DockWindowList.items(for: [window("Trip", onScreen: false)]).map(\.isFront) == [false])
        #expect(DockWindowList.items(for: []).isEmpty)
    }

    @Test
    func anOrdinaryWindowInFront_leavesTheChatsUnmarked() {
        let items = DockWindowList.items(for: [window("Trip"), window("Taxes")], otherWindowInFront: true)
        #expect(items.map(\.isFront) == [false, false])
    }

    @Test
    func equalTitles_nameTheAgent_andOthersDoNot() {
        let items = DockWindowList.items(for: [
            window("New Chat", agent: "Ada"), window("Trip", agent: "Ada"), window("New Chat", agent: "Bo"),
        ])
        #expect(items.map(\.title) == ["New Chat (Ada)", "Trip", "New Chat (Bo)"])
    }

    @Test
    func windowsStillAlike_areNumberedByAge_notByUse() {
        let items = DockWindowList.items(for: [
            window("New Chat", opened: 3), window("New Chat", opened: 1), window("New Chat", opened: 2),
        ])
        #expect(items.map(\.title) == ["New Chat (Osaurus) 3", "New Chat (Osaurus)", "New Chat (Osaurus) 2"])
        let pages = [window("Settings", agent: nil, opened: 1), window("Settings", agent: nil, opened: 2)]
        #expect(DockWindowList.items(for: pages).map(\.title) == ["Settings", "Settings 2"])
    }

    @Test
    func longAndMultilineTitles_fitOneMenuLine() {
        let items = DockWindowList.items(for: [
            window("Plan\n  the trip"), window(String(repeating: "a", count: 200)),
        ])
        #expect(items[0].title == "Plan the trip")
        #expect(items[1].title.count == DockWindowList.maxTitleLength)
        #expect(items[1].title.hasSuffix("…"))
    }
}

@MainActor
@Suite(.serialized)
struct DockChatWindowTests {
    /// The windows are created but never shown.
    @Test
    func everyDockClickOpensAnotherWindow_andTheMenuListsThemAll() async throws {
        try await ChatHistoryTestStorage.run {
            let manager = ChatWindowManager.shared
            let before = manager.windowCount
            var opened: [UUID] = []
            defer { opened.forEach(manager.closeWindow(id:)) }
            for click in 1 ... 2 {
                let action = AppReopenPolicy.action(
                    senderBundleID: AppReopenPolicy.dockBundleID,
                    onboardingPending: false
                )
                #expect(action == .newWindow)
                opened.append(manager.createWindow(showImmediately: false))
                #expect(manager.windowCount == before + click)
            }
            let items = manager.dockWindowItems.filter { opened.contains($0.id) }
            #expect(items.map(\.id) == opened.reversed(), "never focused: the newest first")
            #expect(Set(items.map(\.title)).count == 2)
            #expect(items.allSatisfy { !$0.isFront })
        }
    }

    @Test
    func aWindowIsNamedAfterWhatItShows() async throws {
        try await ChatHistoryTestStorage.run {
            let stored = ChatSessionData(
                id: UUID(),
                title: "Trip to Rome",
                turns: [ChatTurnData(role: .user, content: "Hi")],
                agentId: Agent.defaultId
            )
            let blank = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            let chat = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId, sessionData: stored)
            defer {
                blank.cleanup()
                chat.cleanup()
            }
            #expect(blank.windowTitle == L("New Chat"))
            #expect(chat.windowTitle == "Trip to Rome")
            chat.showAllChats()
            #expect(chat.windowTitle == L("All chats"))
            for (surface, title) in [
                (ChatWindowState.MainSurface.home, L("Spaces")), (.settings, L("Settings")),
                (.insights, L("Insights")), (.help, L("Help")), (.workflows, L("Workflows")),
            ] {
                chat.showMainSurfaceFromRail(surface)
                #expect(chat.windowTitle == title)
            }
        }
    }
}
