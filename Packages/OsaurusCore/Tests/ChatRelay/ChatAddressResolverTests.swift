// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Chat address resolver")
struct ChatAddressResolverTests {
    let senderId = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let otherId = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    let thirdId = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
    let fourthId = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!

    func candidate(_ id: UUID, _ title: String, _ lastActive: Date = Date(timeIntervalSince1970: 1_000))
        -> ChatAddressCandidate
    {
        ChatAddressCandidate(id: id, title: title, lastActive: lastActive)
    }

    @Test func emptyAddressReturnsNotFound() {
        let c = candidate(otherId, "Planner")
        #expect(ChatAddressResolver.resolve("", among: [c], senderId: senderId) == .notFound)
        #expect(ChatAddressResolver.resolve("   \n\t  ", among: [c], senderId: senderId) == .notFound)
    }

    @Test func idMatchLowerAndUpperCase() {
        let c = candidate(otherId, "Planner")
        let lower = otherId.uuidString
        let upper = otherId.uuidString.uppercased()
        #expect(ChatAddressResolver.resolve(lower, among: [c], senderId: senderId) == .resolved(c))
        #expect(ChatAddressResolver.resolve(upper, among: [c], senderId: senderId) == .resolved(c))
    }

    @Test func idEqualToSenderReturnsIsSender() {
        let senderCandidate = candidate(senderId, "Me")
        #expect(
            ChatAddressResolver.resolve(senderId.uuidString, among: [senderCandidate], senderId: senderId) == .isSender
        )
    }

    @Test func unknownIdReturnsNotFound() {
        let c = candidate(otherId, "Planner")
        let unknown = UUID(uuidString: "99999999-9999-9999-9999-999999999999")!
        #expect(ChatAddressResolver.resolve(unknown.uuidString, among: [c], senderId: senderId) == .notFound)
    }

    @Test func titleMatchIgnoresCaseAndSurroundingSpaces() {
        let c = candidate(otherId, "  Planner  ")
        #expect(ChatAddressResolver.resolve("planner", among: [c], senderId: senderId) == .resolved(c))
        #expect(ChatAddressResolver.resolve("  PLANNER\n", among: [c], senderId: senderId) == .resolved(c))
    }

    @Test func titleMatchWithInternalCaseDifference() {
        let c = candidate(otherId, "Daily Brief")
        #expect(ChatAddressResolver.resolve("daily brief", among: [c], senderId: senderId) == .resolved(c))
    }

    @Test func noPrefixMatching() {
        let c = candidate(otherId, "Daily Brief")
        #expect(ChatAddressResolver.resolve("Daily", among: [c], senderId: senderId) == .notFound)
    }

    @Test func twoMatchesMostRecentFirst() {
        let old = candidate(otherId, "Daily Brief", Date(timeIntervalSince1970: 1_000))
        let recent = candidate(thirdId, "daily brief", Date(timeIntervalSince1970: 2_000))
        let result = ChatAddressResolver.resolve("daily brief", among: [old, recent], senderId: senderId)
        #expect(result == .ambiguous([recent, old]))
    }

    @Test func senderExcludedFromTitleMatches() {
        let senderCandidate = candidate(senderId, "Daily Brief", Date(timeIntervalSince1970: 3_000))
        let other = candidate(otherId, "daily brief", Date(timeIntervalSince1970: 1_000))
        #expect(
            ChatAddressResolver.resolve("daily brief", among: [senderCandidate, other], senderId: senderId)
                == .resolved(other)
        )
    }

    @Test func senderAsOnlyTitleMatchReturnsIsSender() {
        let senderCandidate = candidate(senderId, "Daily Brief")
        #expect(ChatAddressResolver.resolve("daily brief", among: [senderCandidate], senderId: senderId) == .isSender)
    }

    @Test func tieOnLastActiveOrderedByIdString() {
        let t = Date(timeIntervalSince1970: 1_000)
        // otherId = ...0002, thirdId = ...0003, fourthId = ...0004
        let a = candidate(thirdId, "Daily Brief", t)
        let b = candidate(otherId, "daily brief", t)
        let c = candidate(fourthId, "DAILY BRIEF", t)
        let result = ChatAddressResolver.resolve("daily brief", among: [a, b, c], senderId: senderId)
        #expect(result == .ambiguous([b, a, c]))
    }
}
