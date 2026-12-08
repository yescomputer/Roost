import Foundation
import RoostContracts
import Testing

struct SearchSafetyRouteTests {
  @Test func onlyResolvesTheReviewedViewerSegment() throws {
    let record = try #require(EndpointRegistry.bundled.reviewed(.rweb078Web1))
    let url = try record.viewerURL("SYNTHETIC-owner")
    #expect(record.matchesRuntimeURL(url))
    #expect(!record.matchesRuntimeURL(try #require(record.baseURL)))
    for id in ["", "../another", "x/y", "x?x=y", "x%2Fy"] {
      #expect(throws: (any Error).self) { try record.viewerURL(id) }
    }
    for text in [
      "http://x.com/i/api/1.1/strato/column/User/SYNTHETIC-owner/search/searchSafetyReadonly",
      "https://example.invalid/i/api/1.1/strato/column/User/SYNTHETIC-owner/search/searchSafetyReadonly",
      url.absoluteString + "?viewer=other", url.absoluteString + "/extra",
    ] {
      #expect(!record.matchesRuntimeURL(try #require(URL(string: text))))
    }
  }
}
