import Foundation
import RoostContracts
import RoostIdentity
import Testing

@testable import RoostNetworking

struct EncodingTests {
  @Test func test_NET_05_graphQLRepresentationsMatchExactBytes() throws {
    let url = try #require(URL(string: "https://x.com/graphql/example/Example"))
    let payload = try GraphQLPayload(
      variables: JSONValue.object(["cursor": .string("a+/%中")]), features: ["flag": .bool(true)])
    let get = try GraphQLEncoder.encode(url: url, payload: payload, encoding: .getJSON)
    #expect(
      get.url?.absoluteString
        == "https://x.com/graphql/example/Example?features=%7B%22flag%22%3Atrue%7D&variables=%7B%22cursor%22%3A%22a%2B%2F%25%E4%B8%AD%22%7D"
    )
    #expect(get.httpBody == nil)
    let object = try GraphQLEncoder.encode(url: url, payload: payload, encoding: .postObject)
    #expect(
      String(data: try #require(object.httpBody), encoding: .utf8)
        == #"{"features":{"flag":true},"variables":{"cursor":"a+/%中"}}"#)
    let strings = try GraphQLEncoder.encode(url: url, payload: payload, encoding: .postJSONString)
    #expect(
      String(data: try #require(strings.httpBody), encoding: .utf8)
        == #"{"features":"{\"flag\":true}","variables":"{\"cursor\":\"a+/%中\"}"}"#)
    #expect(throws: EncodingError.self) {
      try GraphQLPayload(variables: "{\"already\":\"encoded\"}")
    }
    let duplicate = try #require(
      URL(string: "https://x.com/graphql/example/Example?%76ariables=%7B%7D"))
    #expect(throws: EncodingError.self) {
      try GraphQLEncoder.encode(url: duplicate, payload: payload, encoding: .getJSON)
    }
    let omitted = try GraphQLEncoder.encode(
      url: url, payload: GraphQLPayload(variables: JSONValue.object([:])), encoding: .postObject)
    #expect(omitted.httpBody == Data(#"{"variables":{}}"#.utf8))
  }

  @Test func formCodecPreservesRepeatedEmptyAndNonASCIIValues() throws {
    let values = [
      FormField("a", "x=y"), FormField("a", "z"), FormField("b", "t=="), FormField("space", "+ %中"),
      FormField("empty", ""),
    ]
    let encoded = FormEncoder.encode(values)
    #expect(
      String(data: encoded, encoding: .utf8)
        == "a=x%3Dy&a=z&b=t%3D%3D&space=%2B+%25%E4%B8%AD&empty=")
    #expect(try FormEncoder.decode(String(decoding: encoded, as: UTF8.self)) == values)
    #expect(try FormEncoder.decode("c2&a3=2+q") == [FormField("c2", ""), FormField("a3", "2 q")])
    for invalid in ["%", "%0", "%GG", "%FF"] {
      #expect(throws: EncodingError.self) { try PercentEncoding.decode(invalid) }
    }
  }

  @Test func multipartHasCRLFFramingAndRejectsHeaderInjectionAndCollisions() throws {
    let bytes = try MultipartEncoder.encode(
      [
        MultipartPart(
          name: "media", filename: "image.jpg", contentType: "image/jpeg", data: Data([1, 2]))
      ], boundary: "fixture-boundary")
    let prefix = Data(
      "--fixture-boundary\r\nContent-Disposition: form-data; name=\"media\"; filename=\"image.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n"
        .utf8)
    #expect(bytes == prefix + Data([1, 2]) + Data("\r\n--fixture-boundary--\r\n".utf8))
    #expect(throws: EncodingError.self) {
      try MultipartEncoder.encode(
        [MultipartPart(name: "x\r\nHeader: bad", data: Data())], boundary: "a")
    }
    #expect(throws: EncodingError.self) {
      try MultipartEncoder.encode(
        [MultipartPart(name: "x", data: Data("--boundary".utf8))], boundary: "boundary")
    }
  }
}
