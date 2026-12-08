import Foundation
import RoostDomain
import Testing

struct TimelineActionArrangementTests {
  @Test func defaultArrangementMatchesLegacyDefaultsAndRoundTrips() {
    let defaultValue = TimelineActionArrangement.defaultValue
    #expect(defaultValue.visibleActions == [.reply, .repost, .like, .bookmark])
    #expect(defaultValue.storedValue == "reply,repost,like,bookmark,-views,-share")
    #expect(TimelineActionArrangement(storedValue: defaultValue.storedValue) == defaultValue)
    #expect(PreferenceKey.timelineActionArrangement.accepts(defaultValue.storedValue))
    #expect(PreferenceKey.showAuthorHandle.defaultValue == "on")
    #expect(PreferenceKey.showVerificationBadge.defaultValue == "on")
  }

  @Test func rejectsDuplicateMissingOrAllHiddenArrangements() {
    #expect(TimelineActionArrangement(storedValue: "") == nil)
    #expect(TimelineActionArrangement(storedValue: "reply,repost,like") == nil)
    #expect(
      TimelineActionArrangement(storedValue: "reply,reply,like,bookmark,views,share") == nil)
    #expect(
      TimelineActionArrangement(storedValue: "-reply,-repost,-like,-bookmark,-views,-share") == nil)
    #expect(
      TimelineActionArrangement(storedValue: "reply,repost,like,bookmark,views,unknown") == nil)
  }

  @Test func reorderToggleAndLegacyVisibilityStayValid() throws {
    let moved = try #require(TimelineActionArrangement.defaultValue.moving(.like, by: -2))
    #expect(moved.order.first == .like)
    #expect(!moved.isDefault)

    let shown = try #require(moved.setting(.share, visible: true))
    #expect(shown.isVisible(.share))

    // Hiding all actions is refused; at least one must remain visible.
    var single = shown
    for action in TimelinePostAction.allCases where action != .like {
      single = try #require(single.setting(action, visible: false))
    }
    #expect(!single.canHide(.like))
    #expect(single.setting(.like, visible: false) == nil)
  }
}
