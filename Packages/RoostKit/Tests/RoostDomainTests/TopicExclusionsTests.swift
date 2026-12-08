import RoostDomain
import RoostIdentity
import Testing

struct TopicExclusionsTests {
  @Test func opaqueValuesRoundTripAsACanonicalCollection() throws {
    let ids = ["9007199254740993", "0007", "-opaque/+%🪺", "0007"]
    let value = try #require(TopicExclusions(ids))
    #expect(value.ids == ["-opaque/+%🪺", "0007", "9007199254740993"])
    #expect(TopicExclusions(storedValue: value.storedValue) == value)
    #expect(TopicExclusions(storedValue: "[]")?.ids == [])
    #expect(PreferenceKey.topicExclusions.accepts(.account(.init(userID: "synthetic"))))
    #expect(!PreferenceKey.topicExclusions.accepts(.device))
  }

  @Test(arguments: ["null", "{}", "[1]", "[\"\"]", "[\"a\",null]", "[", "false"])
  func malformedValuesNeverBecomeAnEmptySelection(_ raw: String) {
    #expect(TopicExclusions(storedValue: raw) == nil)
    #expect(!PreferenceKey.topicExclusions.accepts(raw))
  }

  @Test func storageBoundsAreCheckedBeforeUsingTheCollection() {
    #expect(TopicExclusions(Array(repeating: "x", count: 129)) == nil)
    #expect(TopicExclusions([String(repeating: "x", count: 1025)]) == nil)
    #expect(TopicExclusions([String(repeating: "🪺", count: 257)]) == nil)
    #expect(TopicExclusions(storedValue: String(repeating: " ", count: 1_048_577)) == nil)
    #expect(TopicExclusions((0..<128).map(String.init))?.ids.count == 128)
    #expect(TopicExclusions([String(repeating: "x", count: 1024)]) != nil)
  }
}
