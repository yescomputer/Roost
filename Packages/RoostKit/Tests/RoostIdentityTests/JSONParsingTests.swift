import Foundation
import RoostIdentity
import Testing

struct JSONParsingTests {
  @Test(arguments: [
    "null", "true", "false", "0", "1", "-1", "1.0", "1e3", "-0.0", "1.25", "1e-400",
    "9007199254740993", "9007199254740993.0", "9.007199254740993e15",
    "9223372036854775807", "9223372036854775808", "-9223372036854775808",
    "-9223372036854775809", "18446744073709551615", "18446744073709551616",
    "0.99999999999999999", "[]", "{}", "[1,]", "{\"a\":1,}",
    "{\"a\":null}", "{\"a\":1,\"a\":2}", "{\"a\":null,\"a\":true}",
    #"{"值":"中文 👩🏽‍💻","nested":[{},[],null,true,false,1,"1"]}"#,
    #""\"\\\/\b\f\n\r\t\u0000\u4e2d\uD83D\uDE00""#,
    #"{"a":"x","\u0061":"y"}"#, "\u{feff} [null] \n",
  ])
  func wireParsingPreservesCodableSemantics(text: String) throws {
    let data = Data(text.utf8)
    let legacy = try JSONDecoder().decode(JSONValue.self, from: data)
    let parsed = try JSONValue.parse(data)
    #expect(parsed == legacy)
    #expect(try JSONValue.parse(JSONEncoder().encode(parsed)) == parsed)
  }

  @Test func booleansNumbersNullsAndMissingKeysRemainDistinct() throws {
    let value = try JSONValue.parse(Data(#"{"boolean":true,"integer":1,"null":null}"#.utf8))
    #expect(value.at(["boolean"]) == .bool(true))
    #expect(value.at(["integer"]) == .integer(1))
    #expect(value.at(["null"]) == .null)
    #expect(value.at(["missing"]) == nil)
    #expect(try JSONValue.parse(Data("9007199254740993.0".utf8)) == .integer(9_007_199_254_740_993))
  }

  @Test(arguments: [
    "", " ", "null null", "truex", "[", "{", "[1,,]", "{,}", "{\"a\" 1}",
    "{\"a\":}", "{1:true}", "00", "-01", "+1", "1.", "1e", "1e+", "1e400",
    #""\x""#, #""\u123""#, #""\uZZZZ""#, #""\uDC00""#, #""\uD800""#,
    #""\uD800\u0000""#, "\"unclosed", "\"line\nfeed\"", "NaN", "Infinity",
  ])
  func malformedTreesFailWithoutBecomingPartialValues(text: String) {
    let data = Data(text.utf8)
    #expect(throws: (any Error).self) { try JSONDecoder().decode(JSONValue.self, from: data) }
    #expect(throws: DecodingError.self) { try JSONValue.parse(data) }
  }

  @Test func encodingAndNestingBoundariesRemainCompatible() throws {
    let text = #"{"text":"中文 😀","number":9007199254740993}"#
    for encoding in [String.Encoding.utf8, .utf16, .utf16LittleEndian, .utf32BigEndian] {
      let data = try #require(text.data(using: encoding))
      #expect(try JSONValue.parse(data) == JSONDecoder().decode(JSONValue.self, from: data))
    }
    let unsupported = try #require(text.data(using: .utf32))
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(JSONValue.self, from: unsupported)
    }
    #expect(throws: DecodingError.self) { try JSONValue.parse(unsupported) }
    let invalidUTF8 = Data([34, 0xc0, 0xaf, 34])
    #expect(throws: DecodingError.self) { try JSONValue.parse(invalidUTF8) }
  }

  @Test func deepContainersUseABoundedExplicitStack() throws {
    func nested(_ depth: Int) -> Data {
      Data((String(repeating: "[", count: depth) + "0" + String(repeating: "]", count: depth)).utf8)
    }
    // The legacy Codable implementation recurses per node. Compare ordinary depths, then
    // validate the extreme boundary by walking the new result without recursive equality.
    #expect(
      try JSONValue.parse(nested(64)) == JSONDecoder().decode(JSONValue.self, from: nested(64)))
    var value = try JSONValue.parse(nested(512))
    var count = 0
    while case .array(let children) = value {
      #expect(children.count == 1)
      value = try #require(children.first)
      count += 1
    }
    #expect(count == 512 && value == .integer(0))
    #expect(throws: DecodingError.self) { try JSONValue.parse(nested(513)) }
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(JSONValue.self, from: nested(513))
    }
  }

  @Test func generatedTreesKeepEscapesAndNestedIdentity() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    for count in [0, 1, 10, 100] {
      let tree = JSONValue.object([
        "entries": .array(
          (0..<count).map { index in
            .object([
              "id": .string("0009007199254740993-\(index)"),
              "text": .string("中文 👩🏽‍💻\n\t\"\\/\u{0000}"),
              "count": .integer(Int64(index)), "nested": .array([.null, .bool(index % 2 == 0)]),
            ])
          })
      ])
      #expect(try JSONValue.parse(encoder.encode(tree)) == tree)
    }
  }
}
