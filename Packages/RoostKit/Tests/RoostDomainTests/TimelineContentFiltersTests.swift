import Foundation
import RoostDomain
import RoostIdentity
import Testing

struct TimelineContentFiltersTests {
  private let account = AccountID(userID: "reader")
  @Test func filtersRoundTripByTimelineWithoutAccountDataOrChangingQueries() throws {
    let list = QueryIdentity(account: account, timeline: .list, owner: "list-a")
    let other = QueryIdentity(account: account, timeline: .list, owner: "list-b")
    let following = QueryIdentity(account: account, timeline: .home, sort: "latest")
    let ranked = QueryIdentity(account: account, timeline: .home, sort: "ranked")
    let first = try #require(TimelineContentFilters().setting([.reposts, .quotes], for: list))
    let all = try #require(first.setting([.media], for: following))
    let decoded = try #require(TimelineContentFilters(storedValue: all.storedValue))
    #expect(decoded.hidden(in: list) == [.reposts, .quotes])
    #expect(decoded.hidden(in: other).isEmpty && decoded.hidden(in: ranked).isEmpty)
    #expect(decoded.hidden(in: following) == [.media])
    #expect(!all.storedValue.contains(account.userID))
    #expect(!PreferenceGroup.portableKeys.contains(.timelineContentFilters))
    #expect(PreferenceKey.timelineContentFilters.accepts(.account(account)))
    #expect(!PreferenceKey.timelineContentFilters.accepts(.device))
    let cleared = try #require(decoded.setting([], for: list))
    #expect(cleared.hidden(in: list).isEmpty && cleared.hidden(in: following) == [.media])
  }
  @Test(arguments: ["image", "video"])
  func mediaSearchCannotHideItsEntireResultType(_ category: String) throws {
    let query = QueryIdentity(
      account: account, timeline: .search, child: category, filter: "SYNTHETIC")
    #expect(TimelineContentFilters.availableTypes(in: query) == [.reposts, .replies, .quotes])
    #expect(TimelineContentFilters().setting([.media], for: query) == nil)
    let saved =
      #"{"version":1,"timelines":[{"scope":{"timeline":"search","child":"CATEGORY","sort":"latest","filter":"SYNTHETIC"},"hidden":["media","reposts"]}]}"#
      .replacingOccurrences(of: "CATEGORY", with: category)
    let preferences = try #require(TimelineContentFilters(storedValue: saved))
    #expect(preferences.hidden(in: query) == [.reposts])
    let top = QueryIdentity(account: account, timeline: .search, filter: "SYNTHETIC")
    #expect(TimelineContentFilters.availableTypes(in: top).contains(.media))
  }

  @Test func corruptUnknownAndOversizedValuesCannotEnableFilters() throws {
    #expect(TimelineContentFilters(storedValue: "{\"version\":2,\"timelines\":[]}") == nil)
    #expect(TimelineContentFilters(storedValue: "[]") == nil)
    #expect(TimelineContentFilters(storedValue: String(repeating: " ", count: 1_048_577)) == nil)
    let query = QueryIdentity(account: account, timeline: .list, owner: "list")
    let valid = try #require(TimelineContentFilters().setting([.reposts], for: query))
    #expect(
      TimelineContentFilters(
        storedValue: valid.storedValue.replacingOccurrences(
          of: "reposts", with: "future")) == nil)
    #expect(
      TimelineContentFilters(
        storedValue: valid.storedValue.replacingOccurrences(
          of: "[\"reposts\"]", with: "[\"reposts\",\"reposts\"]")) == nil)
    #expect(!TimelineContentFilters.supports(QueryIdentity(account: account, timeline: .post)))
    #expect(
      !TimelineContentFilters.supports(QueryIdentity(account: account, timeline: .notifications)))
  }
  @Test func peopleAndListSearchesHaveNoPostTypeFilters() throws {
    let posts = QueryIdentity(account: account, timeline: .search, filter: "roost")
    let people = QueryIdentity(account: account, timeline: .search, child: "user", filter: "roost")
    let lists = QueryIdentity(account: account, timeline: .search, child: "list", filter: "roost")
    #expect(TimelineContentFilters.supports(posts))
    #expect(!TimelineContentFilters.supports(people) && !TimelineContentFilters.supports(lists))
    #expect(TimelineContentFilters.availableTypes(in: people).isEmpty)
    #expect(TimelineContentFilters().setting([.replies], for: people) == nil)
    // A choice saved before this rule stays readable and simply no longer applies.
    let saved = try #require(TimelineContentFilters().setting([.replies], for: posts))
    let legacy = saved.storedValue.replacingOccurrences(
      of: "\"filter\":\"roost\"", with: "\"child\":\"user\",\"filter\":\"roost\"")
    let restored = try #require(TimelineContentFilters(storedValue: legacy))
    #expect(restored.hidden(in: people).isEmpty)
  }
  @Test func capacityFailurePreservesAllExistingChoices() throws {
    var choices = TimelineContentFilters()
    for index in 0..<128 {
      choices = try #require(
        choices.setting(
          [.replies],
          for: QueryIdentity(
            account: account, timeline: .list, owner: "list-\(index)")))
    }
    let overflow = QueryIdentity(account: account, timeline: .list, owner: "overflow")
    #expect(choices.setting([.media], for: overflow) == nil)
    #expect(
      choices.hidden(in: QueryIdentity(account: account, timeline: .list, owner: "list-0"))
        == [.replies])
    #expect(TimelineContentFilters(storedValue: choices.storedValue) != nil)
  }
}
