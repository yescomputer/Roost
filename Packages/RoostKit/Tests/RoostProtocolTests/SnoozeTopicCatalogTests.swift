import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct SnoozeTopicCatalogTests {
  private func fixture(_ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-018")
    )
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    return try #require(value.at(["payload"]))
  }

  @Test func capturedCatalogPreservesOrderAndDistinctOpaqueValues() throws {
    let topics = try SnoozeTopicCatalog.parse(fixture("catalog-probe"))
    #expect(topics.count == 9)
    #expect(Set(topics.map(\.id)).count == 9)
    #expect(topics.allSatisfy { $0.id.hasPrefix("synthetic-") })
    #expect(topics.allSatisfy { $0.label == "[redacted]" && $0.iconName == "[redacted]" })
  }

  @Test func emptyCatalogIsDifferentFromMalformedOrDuplicateData() throws {
    #expect(try SnoozeTopicCatalog.parse(fixture("catalog-empty")).isEmpty)
    #expect(throws: SnoozeCatalogError.duplicateValue) {
      try SnoozeTopicCatalog.parse(fixture("catalog-duplicate"))
    }
    #expect(throws: SnoozeCatalogError.malformed) { try SnoozeTopicCatalog.parse(.object([:])) }
  }

  @Test func pipelineDataAndCapturedEnvelopeUseExplicitRoots() throws {
    let response = try fixture("catalog-probe")
    let data = try #require(response.at(["data"]))
    #expect(try SnoozeTopicCatalog.parseData(data) == SnoozeTopicCatalog.parse(response))
    #expect(throws: SnoozeCatalogError.malformed) { try SnoozeTopicCatalog.parseData(response) }
    #expect(throws: SnoozeCatalogError.malformed) { try SnoozeTopicCatalog.parse(data) }
  }

  @Test func unknownGroupsAreIgnoredButTopicItemsFailClosed() throws {
    var response: JSONValue = .object([
      "data": .object([
        "viewer_v2": .object([
          "timeline_filters": .array([
            .object(["filter_type": .string("SYNTHETIC_OTHER"), "filters": .string("unrelated")])
          ])
        ])
      ])
    ])
    #expect(try SnoozeTopicCatalog.parse(response).isEmpty)
    response = .object([
      "data": .object([
        "viewer_v2": .object([
          "timeline_filters": .array([
            .object([
              "filter_type": .string("Topic"),
              "filters": .array([
                .object([
                  "value": .string("SYNTHETIC"), "label": .string("  "),
                  "icon_name": .string("icon"),
                ])
              ]),
            ])
          ])
        ])
      ])
    ])
    #expect(throws: SnoozeCatalogError.malformed) { try SnoozeTopicCatalog.parse(response) }
  }

  @Test func errorEnvelopeAndOversizedCatalogAreRejected() throws {
    let response: JSONValue = .object([
      "errors": .array([.object(["code": .number(88)])]),
      "data": .object(["viewer_v2": .object(["timeline_filters": .array([])])]),
    ])
    #expect(throws: SnoozeCatalogError.serviceFailed) { try SnoozeTopicCatalog.parse(response) }
    let large: JSONValue = .object([
      "data": .object([
        "viewer_v2": .object([
          "timeline_filters": .array(
            Array(repeating: .object([:]), count: 33))
        ])
      ])
    ])
    #expect(throws: SnoozeCatalogError.oversized) { try SnoozeTopicCatalog.parse(large) }
  }
}
