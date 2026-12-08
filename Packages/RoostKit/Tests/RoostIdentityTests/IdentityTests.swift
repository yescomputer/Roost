import Foundation
import RoostIdentity
import Testing

struct IdentityTests {
  @Test func topicExclusionsCanonicalizeWithoutChangingLegacyQueryEncoding() throws {
    let legacy = Data(
      #"{"account":{"provider":"x","userID":"SYNTHETIC"},"child":"child","filter":"filter","owner":"owner","sort":"ranked","timeline":"home","topic":"topic","version":1}"#
        .utf8)
    let decoder = JSONDecoder()
    let original = try decoder.decode(QueryIdentity.self, from: legacy)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    #expect(original.excludedTopicIDs.isEmpty)
    #expect(try encoder.encode(original) == legacy)
    let a = QueryIdentity(
      account: original.account, timeline: .home, sort: "ranked",
      excludedTopicIDs: ["0009007199254740993", "opaque=+/%", "0009007199254740993"])
    let reordered = QueryIdentity(
      account: original.account, timeline: .home, sort: "ranked",
      excludedTopicIDs: ["opaque=+/%", "0009007199254740993"])
    let another = QueryIdentity(
      account: original.account, timeline: .home, sort: "ranked",
      excludedTopicIDs: ["opaque=+/%"])
    #expect(a == reordered && a != another)
    #expect(try encoder.encode(a) == encoder.encode(reordered))
    #expect(try decoder.decode(QueryIdentity.self, from: encoder.encode(a)) == a)
    let unfiltered = QueryIdentity(account: original.account, timeline: .home, sort: "ranked")
    #expect(a != unfiltered && Set([a, reordered, another, unfiltered]).count == 3)
    var value = try #require(
      JSONSerialization.jsonObject(with: encoder.encode(a)) as? [String: Any])
    value["excludedTopicIDs"] = ["opaque=+/%", "0009007199254740993", "opaque=+/%"]
    #expect(
      try decoder.decode(QueryIdentity.self, from: JSONSerialization.data(withJSONObject: value))
        == a)
    value["excludedTopicIDs"] = "opaque=+/%"
    #expect(throws: DecodingError.self) {
      try decoder.decode(QueryIdentity.self, from: JSONSerialization.data(withJSONObject: value))
    }
  }

  @Test func test_SESSION_01_rejectsOtherAccountGenerationAndCredential() throws {
    let account = AccountID(userID: "synthetic-a")
    let original = CredentialRef(
      account: AccountRef(id: account, sessionGeneration: 1), audience: .xWeb, mode: .cookie,
      revision: 1)
    let lease = RequestLease(credential: original, queryGeneration: 4)
    try lease.validate(current: original, queryGeneration: 4)
    let replacements = [
      CredentialRef(
        account: AccountRef(id: AccountID(userID: "synthetic-b"), sessionGeneration: 1),
        audience: .xWeb, mode: .cookie, revision: 1),
      CredentialRef(
        account: AccountRef(id: account, sessionGeneration: 2), audience: .xWeb, mode: .cookie,
        revision: 1),
      CredentialRef(account: original.account, audience: .xWeb, mode: .cookie, revision: 2),
      CredentialRef(account: original.account, audience: .xchat, mode: .bearerToken, revision: 1),
    ]
    for replacement in replacements {
      #expect(throws: OwnershipError.self) {
        try lease.validate(current: replacement, queryGeneration: 4)
      }
    }
    #expect(throws: OwnershipError.self) {
      try lease.validate(current: original, queryGeneration: 5)
    }
  }

  @Test func opaqueIDsAndOccurrenceIdentitySurviveRoundTrip() throws {
    let account = AccountID(userID: "00090071992547409931234")
    let query = QueryIdentity(account: account, timeline: .home)
    let post = PostIdentity(postID: "00092233720368547758070")
    let first = OccurrenceIdentity(
      entry: EntryIdentity(query: query, entryID: "repost-a"), post: post,
      sortIndex: "99999999999999999999")
    let second = OccurrenceIdentity(
      entry: EntryIdentity(query: query, entryID: "repost-b"), post: post,
      sortIndex: "99999999999999999998")
    #expect(first != second)
    #expect(first.post == second.post)
    #expect(
      try JSONDecoder().decode(OccurrenceIdentity.self, from: JSONEncoder().encode(first)) == first)
    #expect(query != QueryIdentity(account: account, timeline: .home, sort: "ranked"))
  }

  @Test func test_MODEL_01_missingNullAndValueStayDistinct() throws {
    struct Patch: Decodable {
      let name: FieldInput<String>
      enum CodingKeys: CodingKey { case name }
      init(from decoder: any Decoder) throws {
        name = try decoder.container(keyedBy: CodingKeys.self).field(String.self, forKey: .name)
      }
    }
    let decoder = JSONDecoder()
    #expect(try decoder.decode(Patch.self, from: Data("{}".utf8)).name == .missing)
    #expect(try decoder.decode(Patch.self, from: Data(#"{"name":null}"#.utf8)).name == .null)
    #expect(try decoder.decode(Patch.self, from: Data(#"{"name":""}"#.utf8)).name == .value(""))
  }

  @Test func integersDoNotRoundThroughDouble() throws {
    let raw = Data("9007199254740993".utf8)
    let value = try JSONDecoder().decode(JSONValue.self, from: raw)
    #expect(value == .integer(9_007_199_254_740_993))
    #expect(try JSONEncoder().encode(value) == raw)
  }
}
