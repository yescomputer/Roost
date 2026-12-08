import Foundation
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostDomain
@testable import RoostUI

struct ExplorePresentationTests {
  @Test func chineseTrendContextUsesNaturalSpacingAndParticlesOnlyForChinese() {
    let chinese = Locale(identifier: "zh_CN")
    #expect(TrendContextFormat.string("美国 的趋势", locale: chinese) == "美国的趋势")
    #expect(TrendContextFormat.string("摇滚音乐 趋势", locale: chinese) == "摇滚音乐的趋势")
    #expect(TrendContextFormat.string("美国的趋势", locale: chinese) == "美国的趋势")
    #expect(TrendContextFormat.string("SYNTHETIC science", locale: chinese) == "SYNTHETIC science")
    #expect(TrendContextFormat.string("美国 的趋势", locale: Locale(identifier: "en_US")) == "美国 的趋势")
  }

  @Test func opaqueDiscoveryModulesDisappearWithoutRemovingValidTargets() async throws {
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-reader"), sessionGeneration: 1)
    let url = try #require(URL(string: "https://x.com/i/events/SYNTHETIC-event"))
    for timeline in [TimelineKind.explore, .exploreSegment, .newsStory, .connectPeople, .home] {
      let query = QueryIdentity(account: owner.id, timeline: timeline)
      let binding = TimelineBinding(slotID: UUID(), identity: UUID(), query: query, account: owner)
      var state = TimelineState(query: query)
      func entry(_ id: String, _ content: TimelineEntryContent) -> TimelineEntry {
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: id), sortIndex: "1", content: content)
      }
      let frame = TimelineItemContent.unknown(rawType: "TimelineFrame", link: url)
      state.entries = [
        entry("frame", .item(frame)),
        entry("unknown", .item(.unknown(rawType: "SYNTHETIC-future", link: nil))),
        entry("known", .item(.tile(title: "SYNTHETIC named content", link: url))),
        entry("linked", .item(.unknown(rawType: "SYNTHETIC-future", link: url))),
      ]
      let snapshot = TimelineSnapshot(binding: binding, state: state, posts: [:], users: [:])
      let rows = try await TimelineProjector().project(snapshot)
      #expect(!rows.contains { $0.id.entryID == "frame" })
      #expect(rows.contains { $0.id.entryID == "unknown" } == (timeline == .home))
      #expect(
        rows.flatMap(\.children).contains {
          $0.content == .tile(title: "SYNTHETIC named content", link: url)
        })
      #expect(rows.flatMap(\.children).contains { $0.content == .unavailable(link: url) })
      #expect(snapshot.state.entries.count == 4)
    }
  }
}
