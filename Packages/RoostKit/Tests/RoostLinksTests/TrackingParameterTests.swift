import Foundation
import RoostLinks
import Testing

struct TrackingParameterTests {
  @Test func preservesExactQuerySpellingOrderAndFragment() throws {
    let base = "https://example.org/a%2Fb"
    let query = "id=1&id=2&q=a+b%20c&redirect=%2f%3Futm_source%3Dx&t=42&invite=ok&flag&empty="
    let url = try #require(URL(string: base + "?UTM_source=x&" + query + "&%67clid=3#part?x"))
    #expect(
      SafeTextURL.removingTracking(from: url).absoluteString == base + "?" + query + "#part?x")
    let tracked = try #require(URL(string: base + "?utm_term&fbclid=f&twclid=t&gclid=g#abc"))
    #expect(SafeTextURL.removingTracking(from: tracked).absoluteString == base + "#abc")
  }

  @Test(arguments: [
    "https://example.org/#anchor?utm_medium=foo",
    "https://example.org/a?utm_source=foo&X-Amz-Signature=abc",
    "https://example.org/a?%73ig=abc&fbclid=foo",
    "https://example.org/a?utm_source=foo&token=abc",
    "https://example.org/a?si=keep&s=20&t=45&ref=author&gclid_extra=1",
    "roost://post/123?utm_source=test", "file:///tmp/abc?utm_source=x",
  ])
  func leavesOtherURLsAlone(_ raw: String) throws {
    let url = try #require(URL(string: raw))
    #expect(SafeTextURL.removingTracking(from: url) == url)
  }
}
