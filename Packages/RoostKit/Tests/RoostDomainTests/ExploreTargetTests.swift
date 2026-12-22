import RoostDomain
import Testing

struct ExploreTargetTests {
  @Test func aPlusInATrendsLinkIsASpace() {
    #expect(
      ExploreTarget.parse("twitter://search?query=%22Kyle+Williams%22")
        == .search("\"Kyle Williams\""))
    #expect(ExploreTarget.parse("https://x.com/search?q=a+b") == .search("a b"))
    // A real plus sign arrives encoded.
    #expect(ExploreTarget.parse("https://x.com/search?q=C%2B%2B+news") == .search("C++ news"))
  }
}
