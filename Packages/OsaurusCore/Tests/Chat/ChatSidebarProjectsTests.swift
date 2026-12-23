//
//  ChatSidebarProjectsTests.swift
//  osaurusTests
//
//  The sidebar's project entry points: which one shows (header, the
//  "New Project…" row, or nothing) and how a typed name is validated.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite
struct ChatSidebarProjectsTests {

    @Test("with no projects the compact New Project row shows")
    func noProjectsShowsLinkRow() {
        #expect(
            ChatSessionSidebar.projectsEntryPoint(totalProjects: 0, visibleProjects: 0, isFiltering: false)
                == .linkRow
        )
    }

    @Test("with projects the Projects header shows")
    func projectsShowHeader() {
        #expect(
            ChatSessionSidebar.projectsEntryPoint(totalProjects: 3, visibleProjects: 3, isFiltering: false)
                == .header
        )
    }

    @Test("a search keeps the header for matches and shows nothing otherwise")
    func searchNarrowsEntryPoint() {
        #expect(
            ChatSessionSidebar.projectsEntryPoint(totalProjects: 3, visibleProjects: 1, isFiltering: true)
                == .header
        )
        #expect(
            ChatSessionSidebar.projectsEntryPoint(totalProjects: 3, visibleProjects: 0, isFiltering: true)
                == .none
        )
        #expect(
            ChatSessionSidebar.projectsEntryPoint(totalProjects: 0, visibleProjects: 0, isFiltering: true)
                == .none
        )
    }

    @Test("a project name is trimmed and an empty one is refused")
    func projectNameValidation() {
        #expect(ChatSessionSidebar.validatedProjectName("Kenseme") == "Kenseme")
        #expect(ChatSessionSidebar.validatedProjectName("  Kenseme \n") == "Kenseme")
        #expect(ChatSessionSidebar.validatedProjectName("My  Project") == "My  Project")
        #expect(ChatSessionSidebar.validatedProjectName("") == nil)
        #expect(ChatSessionSidebar.validatedProjectName(" \t\n ") == nil)
    }
}
