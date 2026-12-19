import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

/// The search page's Explore card shows the first trends Explore already showed the account,
/// never another account's, never one the reader hid, and reads nothing itself.
@MainActor
struct ExploreGlanceTests {
  private static let owner = AccountRef(
    id: AccountID(userID: "SYNTHETIC-glance"), sessionGeneration: 1)
  private static let other = AccountRef(
    id: AccountID(userID: "SYNTHETIC-glance-other"), sessionGeneration: 1)
  private static func trend(_ name: String) -> ExploreTrend {
    ExploreTrend(name: name, context: nil, postCount: nil, target: .search(name))
  }

  @Test func showsTheFirstThreeTrendsForItsOwnAccountOnly() {
    let glance = ExploreGlanceModel(owner: Self.owner)
    #expect(glance.names(for: Self.owner).isEmpty)
    glance.record(["A", "B", "A", "C", "D"].map(Self.trend), owner: Self.owner)
    #expect(glance.names(for: Self.owner) == ["A", "B", "C"])
    #expect(glance.names(for: Self.other).isEmpty)
    // Another account's trends are not recorded.
    glance.record([Self.trend("X")], owner: Self.other)
    #expect(glance.names(for: Self.owner) == ["A", "B", "C"])
    // A page without trends keeps what was shown before.
    glance.record([], owner: Self.owner)
    #expect(glance.names(for: Self.owner) == ["A", "B", "C"])
  }

  @Test func skipsHiddenTrendsAndForgetsOnInvalidation() {
    let glance = ExploreGlanceModel(owner: Self.owner)
    glance.record(["A", "B", "C", "D"].map(Self.trend), owner: Self.owner)
    #expect(
      glance.names(for: Self.owner, hiding: [Self.trend("B").identity]) == ["A", "C", "D"])
    glance.invalidate()
    #expect(glance.names(for: Self.owner).isEmpty)
    glance.record([Self.trend("E")], owner: Self.owner)
    #expect(glance.names(for: Self.owner).isEmpty)
  }
}
