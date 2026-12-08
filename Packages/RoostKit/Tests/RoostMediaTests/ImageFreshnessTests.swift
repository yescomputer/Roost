import Foundation
import RoostNetworking
import Testing

@testable import RoostMedia

struct ImageFreshnessTests {
  private func response(_ headers: [String: String], start: Date? = nil, received: Date? = nil)
    throws -> NetworkResponse
  {
    NetworkResponse(
      url: try #require(URL(string: "https://example.invalid/image")), status: 200,
      headers: headers, requestStartedAt: start, responseReceivedAt: received)
  }
  @Test func maxAgeAccountsForAgeDateTransferAndResidence() throws {
    let baseline = try #require(ISO8601DateFormatter().date(from: "2015-10-21T07:28:00Z"))
    let response = try response(
      [
        "Date": "Wed, 21 Oct 2015 07:28:00 GMT", "Age": "30",
        "Cache-Control": "public, max-age=100",
      ], start: baseline.addingTimeInterval(10), received: baseline.addingTimeInterval(20))
    #expect(ImageCacheFreshness.maxAge(response, now: baseline.addingTimeInterval(25)) == 55)
    let apparent = try self.response(
      ["Date": "Wed, 21 Oct 2015 07:28:00 GMT", "Cache-Control": "max-age=100"], start: baseline,
      received: baseline.addingTimeInterval(20))
    #expect(ImageCacheFreshness.maxAge(apparent, now: baseline.addingTimeInterval(25)) == 75)
  }
  @Test func expiresIsFallbackAndMalformedOrConflictingHintsAreStale() throws {
    let baseline = try #require(ISO8601DateFormatter().date(from: "2015-10-21T07:28:00Z"))
    let value = try response(
      ["Date": "Wed, 21 Oct 2015 07:28:00 GMT", "Expires": "Wed, 21 Oct 2015 07:29:00 GMT"],
      start: baseline, received: baseline)
    #expect(ImageCacheFreshness.maxAge(value, now: baseline.addingTimeInterval(10)) == 50)
    for header in ["max-age=bad", "max-age=1, max-age=2", "no-cache, max-age=100", "max-age=-1"] {
      #expect(ImageCacheFreshness.maxAge(try response(["Cache-Control": header])) == 0)
    }
    #expect(ImageCacheFreshness.maxAge(try response(["Expires": "invalid"])) == 0)
    #expect(ImageCacheFreshness.maxAge(try response([:])) == nil)
  }
  @Test func httpDatesParseEveryRFC9110FormWithoutAFormatterForTheFixedForm() throws {
    let instant = try #require(ISO8601DateFormatter().date(from: "1994-11-06T08:49:37Z"))
    for value in [
      "Sun, 06 Nov 1994 08:49:37 GMT", " Sun, 06 Nov 1994 08:49:37 GMT ",
      "Sunday, 06-Nov-94 08:49:37 GMT", "Sun Nov  6 08:49:37 1994",
    ] {
      #expect(ImageCacheFreshness.date(value) == instant)
    }
    let leap = try #require(ISO8601DateFormatter().date(from: "2024-02-29T23:59:59Z"))
    #expect(ImageCacheFreshness.date("Thu, 29 Feb 2024 23:59:59 GMT") == leap)
    let epoch = Date(timeIntervalSince1970: 0)
    #expect(ImageCacheFreshness.date("Thu, 01 Jan 1970 00:00:00 GMT") == epoch)
    for invalid in [
      "Thu, 29 Feb 2023 23:59:59 GMT", "Sun, 06 Nov 1994 24:49:37 GMT",
      "Sun, 06 Foo 1994 08:49:37 GMT", "",
    ] {
      #expect(ImageCacheFreshness.date(invalid) == nil)
    }
  }
  @Test func explicitMaxAgeWinsOverExpiresAndOverflowNeverBecomesFreshForever() throws {
    #expect(
      ImageCacheFreshness.maxAge(
        try response(["Cache-Control": "max-age=\"20\"", "Age": "5", "Expires": "invalid"])) == 15)
    #expect(
      ImageCacheFreshness.maxAge(
        try response(["Cache-Control": "max-age=" + String(repeating: "9", count: 400)]))
        == 2_147_483_648)
    #expect(
      ImageCacheFreshness.maxAge(try response(["Cache-Control": "max-age=60", "Age": "invalid"]))
        == 0)
  }
}
