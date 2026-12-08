import Foundation
import RoostIdentity
import Testing

@testable import RoostProtocol

/// The byte-level marker checks must hide at least every row the normalized-string checks did.
struct PromotedContentTests {
  private static func referenceKey(_ key: String) -> Bool {
    let normalized = key.replacingOccurrences(of: "_", with: "").lowercased()
    return normalized.hasPrefix("promoted") || normalized.hasPrefix("promotion")
      || ["admetadata", "advertiserresults"].contains(normalized)
  }

  private static func referenceFlag(_ key: String) -> Bool {
    key.replacingOccurrences(of: "_", with: "").lowercased() == "ispromoted"
  }

  @Test func keyChecksAgreeWithNormalizedStrings() {
    let keys = [
      "promotedMetadata", "promoted_metadata", "Promoted", "PROMOTION_info", "promot", "promo",
      "adMetadata", "ad_metadata", "ADMETADATA", "adMetadataX", "advertiserResults",
      "advertiser_results", "advertiserResult", "isPromoted", "is_promoted", "IS_PROMOTED",
      "isPromotedX", "_p_r_o_m_o_t_e_d_", "prom_oted", "legacy", "", "_", "promotédX",
      "promotedé", "ﬁpromoted", "unpromoted",
    ]
    for key in keys {
      #expect(PromotedContent.isMarkerKey(key) == Self.referenceKey(key), "\(key)")
      #expect(PromotedContent.isPromotedFlag(key) == Self.referenceFlag(key), "\(key)")
    }
  }

  @Test func valueCheckFindsPromotedInAnyAsciiCase() {
    for text in ["promoted-tweet-1", "TimelinePromotedItem", "xxPROMOTEDxx", "pppromoted"] {
      #expect(PromotedContent.containsPromoted(text))
    }
    for text in ["promote", "promotion", "", "tweet-1", "promo ted"] {
      #expect(!PromotedContent.containsPromoted(text))
    }
  }

  @Test func walkStillFindsNestedMarkersAndSkipsPayloads() throws {
    func json(_ text: String) throws -> JSONValue { try JSONValue.parse(Data(text.utf8)) }
    #expect(
      PromotedContent.containsMarker(
        try json(#"{"content":{"itemContent":{"promoted_metadata":{"a":1}}}}"#)))
    #expect(PromotedContent.containsMarker(try json(#"{"entryId":"promoted-tweet-12"}"#)))
    #expect(PromotedContent.containsMarker(try json(#"{"a":[{"b":{"isPromoted":true}}]}"#)))
    #expect(!PromotedContent.containsMarker(try json(#"{"a":[{"b":{"isPromoted":false}}]}"#)))
    #expect(!PromotedContent.containsMarker(try json(#"{"promotedMetadata":null}"#)))
    #expect(!PromotedContent.containsMarker(try json(#"{"payload":{"promotedMetadata":1}}"#)))
    #expect(!PromotedContent.containsMarker(try json(#"{"text":"promoted"}"#)))
    #expect(
      !PromotedContent.containsMarker(
        try json(#"{"items":[{"promotedMetadata":1}]}"#), excludingModuleChildren: true))
  }
}
