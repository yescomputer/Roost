import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

/// One look for one kind of element: account rows, root bars and counts written by X.
struct UniformElementTests {
  private static func user(_ id: String) -> TimelineChildRow {
    TimelineChildRow(
      id: id,
      content: .user(
        UserRowModel(
          id: UserIdentity(userID: "SYNTHETIC-" + id), name: id, username: id, avatar: nil,
          bio: nil, followers: nil, following: nil, available: true)))
  }

  @Test func accountsInOneModuleAreDividedLikeRows() {
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .connectPeople)
    let row = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "who-to-follow"), pinned: false,
      children: [Self.user("a"), Self.user("b"), .init(id: "more", content: .label("More"))],
      occurrences: [])
    #expect(!row.dividesRow(before: 0))
    #expect(row.dividesRow(before: 1))
    // Only between two accounts; anything else in the module keeps the module's spacing.
    #expect(!row.dividesRow(before: 2))
    #expect(!row.dividesRow(before: 3))
  }

  @Test func trendsInOneModuleAreDividedLikeRows() {
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .explore)
    let trends = ["One", "Two"].map {
      TimelineChildRow(
        id: $0,
        content: .trend(ExploreTrend(name: $0, context: nil, postCount: nil, target: nil)))
    }
    let row = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "trends"), pinned: false,
      children: trends + [Self.user("a")], occurrences: [])
    #expect(row.dividesRow(before: 1) && !row.dividesRow(before: 2))
  }

  @Test func everyTimelineRootHasNewPostInItsBar() {
    for tab in [AppTab.notifications, .bookmarks, .communities, .history, .likes] {
      #expect(AppTab.showsComposeButton(tab, hideHomeComposer: true))
    }
    // Only Home answers to its own setting.
    #expect(AppTab.showsComposeButton(.home, hideHomeComposer: false))
    #expect(!AppTab.showsComposeButton(.home, hideHomeComposer: true))
    // Search keeps its filters; Lists and Drafts their own Create; Messages has none.
    for tab in [AppTab.search, .lists, .drafts, .messages] {
      #expect(!AppTab.showsComposeButton(tab, hideHomeComposer: false))
    }
  }

  @Test func trendPostCountsUseTheAppsNumberFormat() {
    let chinese = Locale(identifier: "zh-Hans")
    let english = Locale(identifier: "en")
    #expect(
      TrendPostCountFormat.string("19.2K 条帖子", style: .compact, locale: chinese)
        == "1.9万 条帖子")
    #expect(TrendPostCountFormat.string("131K", style: .compact, locale: chinese) == "13万")
    // As X wrote one on the Explore page: the unit follows the number directly, as in every
    // other compact count, and only the noun is set apart.
    #expect(
      TrendPostCountFormat.string("33.8K 条帖子", style: .compact, locale: chinese)
        == ReadingCountFormat.string(33_800, style: .compact, locale: chinese) + " 条帖子")
    #expect(
      TrendPostCountFormat.string("33.8K 条帖子", style: .compact, locale: chinese)
        == "3.4万 条帖子")
    // X's Chinese notation is a number too, not text that stays as X wrote it.
    #expect(
      TrendPostCountFormat.string("3.4万 条帖子", style: .compact, locale: english)
        == "34K 条帖子")
    #expect(TrendPostCountFormat.string("1.2亿", style: .compact, locale: english) == "120M")
    #expect(
      TrendPostCountFormat.string("3,270 条帖子", style: .compact, locale: chinese) == "3270 条帖子")
    #expect(
      TrendPostCountFormat.string("1.2M posts", style: .compact, locale: english) == "1.2M posts")
    #expect(
      TrendPostCountFormat.string("3270 posts", style: .full, locale: english) == "3,270 posts")
  }

  @Test func trendPostCountsKeepXsTextWhenTheNumberIsUnknown() {
    let chinese = Locale(identifier: "zh-Hans")
    // A shortened count's exact value is not known, so full counts keep X's text.
    #expect(TrendPostCountFormat.string("19.2K 条帖子", style: .full, locale: chinese) == "19.2K 条帖子")
    #expect(TrendPostCountFormat.string("Trending", style: .compact, locale: chinese) == "Trending")
    #expect(TrendPostCountFormat.string("12Kids", style: .compact, locale: chinese) == "12Kids")
  }
}
