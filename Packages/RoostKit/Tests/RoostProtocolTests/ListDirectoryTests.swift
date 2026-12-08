import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

/// Directories bound to one list or user, from redacted official captures and synthetic edges.
struct ListDirectoryTests {
  private let account = AccountID(userID: "synthetic-account")

  @Test func followerPagesStayDistinctAndPageOnlyWithinTheirList() async throws {
    let query = QueryIdentity(account: account, timeline: .listFollowers, owner: "synthetic-list")
    let first = try await normalize("RWEB-046", "followers-first-web", query, path: followers)
    let next = try await normalize(
      "RWEB-046", "followers-next-web", query, path: followers, direction: .append)
    #expect(users(first).count == 20 && users(next).count == 20)
    #expect(Set(users(first)).isDisjoint(with: Set(users(next))))
    #expect(first.patch.instructions.first == .clear && !next.patch.instructions.contains(.clear))
    #expect(lists(first).isEmpty)
    let bottom = try #require(cursor(first, .bottom))
    #expect(bottom.context == ScopedDirectoryNormalizer.cursorContext(query))
    let other = QueryIdentity(account: account, timeline: .listFollowers, owner: "another")
    #expect(bottom.context != ScopedDirectoryNormalizer.cursorContext(other))
    #expect(onlyRedactedPresentationFields(first.issues + next.issues))
  }

  @Test func suggestionsCarryPeopleAndAnEmptyLaterPage() async throws {
    let query = QueryIdentity(
      account: account, timeline: .listSuggestions, owner: "synthetic-list")
    let first = try await normalize("RWEB-047", "suggested-first-web", query, path: suggestions)
    let next = try await normalize(
      "RWEB-047", "suggested-next-web", query, path: suggestions, direction: .append)
    #expect(users(first).count == 1 && users(next).isEmpty)
    #expect(onlyRedactedPresentationFields(first.issues + next.issues))
  }

  @Test(arguments: [
    ("RWEB-046", "followers-list-item-synthetic", TimelineKind.listFollowers),
    ("RWEB-047", "suggested-list-item-synthetic", .listSuggestions),
  ])
  func peopleDirectoriesRejectLists(_ contract: String, _ name: String, _ kind: TimelineKind)
    async throws
  {
    let query = QueryIdentity(account: account, timeline: kind, owner: "synthetic-list")
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize(
        contract, name, query, path: kind == .listFollowers ? followers : suggestions)
    }
  }

  @Test func suggestedListsAreOnePageWithoutTheViewerMembershipFlag() async throws {
    let query = QueryIdentity(account: account, timeline: .listDiscovery, owner: account.userID)
    let batch = try await normalize("RWEB-048", "discovery-web", query, path: discovery)
    #expect(lists(batch).count == 16)
    #expect(lists(batch).allSatisfy { $0.isMember == nil && $0.following != nil })
    #expect(batch.patch.cursors.isEmpty)
    #expect(batch.patch.instructions.contains(.terminate(.append)))
    #expect(onlyRedactedPresentationFields(batch.issues, allowing: ["TimelineMessagePrompt"]))
    let empty = try await normalize("RWEB-048", "discovery-empty-synthetic", query, path: discovery)
    #expect(lists(empty).isEmpty && empty.patch.instructions.first == .clear)
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize("RWEB-048", "discovery-user-item-synthetic", query, path: discovery)
    }
    // Suggestions belong to the signed-in account and have no reviewed older page.
    let other = QueryIdentity(account: account, timeline: .listDiscovery, owner: "another")
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize("RWEB-048", "discovery-web", other, path: discovery)
    }
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize("RWEB-048", "discovery-web", query, path: discovery, direction: .append)
    }
  }

  @Test func listsAUserIsOnPageWithinThatUser() async throws {
    let query = QueryIdentity(
      account: account, timeline: .userLists, owner: "synthetic-user", child: "memberships")
    let own = try await normalize("RWEB-049", "memberships-own-empty-web", query, path: userPath)
    #expect(lists(own).isEmpty)
    let first = try await normalize("RWEB-049", "memberships-first-web", query, path: userPath)
    let next = try await normalize(
      "RWEB-049", "memberships-next-web", query, path: userPath, direction: .append)
    #expect(lists(first).count == 5 && lists(next).count == 4)
    #expect(Set(lists(first).map(\.id)).isDisjoint(with: Set(lists(next).map(\.id))))
    #expect((lists(first) + lists(next)).allSatisfy { $0.isMember == nil && $0.ownerID != nil })
    #expect(
      cursor(first, .bottom)?.context == ScopedDirectoryNormalizer.cursorContext(query))
    #expect(onlyRedactedPresentationFields(own.issues + first.issues + next.issues))
  }

  @Test func aUsersOwnAndFollowedListsAreOnePage() async throws {
    let query = QueryIdentity(
      account: account, timeline: .userLists, owner: "synthetic-user", child: "combined")
    let batch = try await normalize("RWEB-050", "combined-web", query, path: userPath)
    #expect(lists(batch).count == 3 && batch.patch.cursors.isEmpty)
    #expect(onlyRedactedPresentationFields(batch.issues))
    #expect(
      lists(try await normalize("RWEB-050", "combined-empty-synthetic", query, path: userPath))
        .isEmpty)
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize("RWEB-050", "combined-user-item-synthetic", query, path: userPath)
    }
  }

  @Test func ownListsCarryTheAskedUsersMembership() async throws {
    let query = QueryIdentity(
      account: account, timeline: .userLists, owner: "synthetic-target", child: "ownerships")
    let web = try await normalize("RWEB-051", "ownerships-web", query, path: userPath)
    #expect(lists(web).map(\.isMember) == [false] && web.patch.cursors.isEmpty)
    #expect(onlyRedactedPresentationFields(web.issues))
    let synthetic = try await normalize(
      "RWEB-051", "ownerships-member-synthetic", query, path: userPath)
    #expect(lists(synthetic).map(\.isMember) == [true, false])
    // The flag survives a later summary of the same list that does not carry it.
    let edited = ListSummary(id: lists(synthetic)[0].id, name: "Edited")
    #expect(edited.keepingMembership(of: lists(synthetic)[0]).isMember == true)
    await #expect(throws: NormalizationError.missingTimeline) {
      try await normalize(
        "RWEB-051", "ownerships-missing-timeline-synthetic", query, path: userPath)
    }
    // Asking about the signed-in account itself is not this directory.
    let own = QueryIdentity(
      account: account, timeline: .userLists, owner: account.userID, child: "ownerships")
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize("RWEB-051", "ownerships-web", own, path: userPath)
    }
  }

  private let followers = ["list", "subscribers_timeline", "timeline"]
  private let suggestions = ["list", "recommended_users", "timeline"]
  private let discovery = ["list_discovery_list_mixer_timeline", "timeline"]
  private let userPath = ["user", "result", "timeline", "timeline"]

  private func normalize(
    _ contract: String, _ name: String, _ query: QueryIdentity, path: [String],
    direction: LoadDirection = .refresh
  ) async throws -> NormalizedBatch {
    let profile = try NormalizationProfile(
      name: "list-directory", version: 1, timelinePath: path, indexUnit: .unicodeScalar)
    return try await ScopedDirectoryNormalizer.normalize(
      fixture(contract, name), profile: profile,
      context: NormalizationContext(query: query, direction: direction, responseRevision: name))
  }

  private func items(_ batch: NormalizedBatch) -> [TimelineItemContent] {
    batch.patch.instructions.flatMap { instruction -> [TimelineItemContent] in
      guard case .add(let entries) = instruction else { return [] }
      return entries.flatMap { entry -> [TimelineItemContent] in
        switch entry.content {
        case .item(let item): [item]
        case .module(let children): children.map(\.content)
        }
      }
    }
  }
  private func users(_ batch: NormalizedBatch) -> [UserIdentity] {
    items(batch).compactMap { if case .user(let id) = $0 { id } else { nil } }
  }
  private func lists(_ batch: NormalizedBatch) -> [ListSummary] {
    items(batch).compactMap { if case .list(let list) = $0 { list } else { nil } }
  }
  private func cursor(_ batch: NormalizedBatch, _ position: CursorPosition) -> TimelineCursor? {
    if case .value(let cursor) = batch.patch.cursors[position] { return cursor }
    return nil
  }

  /// Redaction invalidates URLs and dates; identity, item kinds and paging stay exact.
  private func onlyRedactedPresentationFields(
    _ issues: [DecodeIssue], allowing types: Set<String> = []
  )
    -> Bool
  {
    issues.allSatisfy { issue in
      (issue.reason == .invalidItem
        && ["image_url", "url", "created_at", "original_img_url"].contains(issue.path.last ?? ""))
        || (issue.reason == .unknownType && types.contains(issue.path.last ?? ""))
    }
  }

  private func fixture(_ contract: String, _ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/" + contract))
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    return try #require(value.at(["payload", "data"]))
  }
}
