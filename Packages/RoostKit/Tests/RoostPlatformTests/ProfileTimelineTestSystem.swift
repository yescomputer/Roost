import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostProtocol
import Testing

nonisolated enum ProfileTimelineWire {
  static func user(_ id: String) -> JSONValue {
    .object([
      "__typename": .string("User"), "rest_id": .string(id),
      "core": .object([
        "name": .string("SYNTHETIC " + id), "screen_name": .string("synthetic_" + id),
      ]),
      "relationship_perspectives": .object(["following": .bool(true), "want_retweets": .bool(true)]
      ),
    ])
  }
  static func tweet(
    _ id: String, author: String, original: JSONValue? = nil, quote: JSONValue? = nil,
    media: Bool = false, partial: Bool = false
  ) -> JSONValue {
    var legacy: [String: JSONValue] = [
      "id_str": .string(id), "user_id_str": .string(author), "conversation_id_str": .string(id),
    ]
    if !partial { legacy["full_text"] = .string("SYNTHETIC body " + id) }
    if let original { legacy["retweeted_status_result"] = .object(["result": original]) }
    if media {
      legacy["extended_entities"] = .object([
        "media": .array([
          .object([
            "id_str": .string("SYNTHETIC-photo"), "type": .string("photo"),
            "media_url_https": .string("https://example.invalid/photo.png"),
            "original_info": .object(["width": .integer(64), "height": .integer(64)]),
          ])
        ])
      ])
    }
    var fields: [String: JSONValue] = [
      "__typename": .string("Tweet"), "rest_id": .string(id),
      "core": .object(["user_results": .object(["result": user(author)])]),
      "legacy": .object(legacy),
    ]
    if let quote { fields["quoted_status_result"] = .object(["result": quote]) }
    return .object(fields)
  }
  static func restricted(_ tweet: JSONValue) -> JSONValue {
    .object([
      "__typename": .string("TweetWithVisibilityResults"), "tweet": tweet,
      "interstitial": .object(["text": .object(["text": .string("SYNTHETIC restricted")])]),
    ])
  }
  static func item(_ tweet: JSONValue) -> JSONValue {
    .object(["itemType": .string("TimelineTweet"), "tweet_results": .object(["result": tweet])])
  }
  static func entry(_ id: String, tweet: JSONValue) -> JSONValue {
    .object([
      "entryId": .string(id), "sortIndex": .string(id),
      "content": .object(["entryType": .string("TimelineTimelineItem"), "itemContent": item(tweet)]
      ),
    ])
  }
  static func cursor(_ token: String) -> JSONValue {
    .object([
      "entryId": .string("cursor-bottom"), "sortIndex": .string("0"),
      "content": .object([
        "entryType": .string("TimelineTimelineCursor"), "cursorType": .string("Bottom"),
        "value": .string(token),
      ]),
    ])
  }
  static func page(_ entries: [JSONValue], terminal: Bool = false) -> JSONValue {
    var instructions: [JSONValue] = [
      .object(["type": .string("TimelineAddEntries"), "entries": .array(entries)])
    ]
    if terminal {
      instructions.append(
        .object(["type": .string("TimelineTerminateTimeline"), "direction": .string("Bottom")]))
    }
    return .object([
      "user": .object([
        "result": .object([
          "timeline": .object(["timeline": .object(["instructions": .array(instructions)])])
        ])
      ])
    ])
  }
}
actor ProfileTimelineTransport: HTTPTransport {
  var pages: [JSONValue]
  var requests: [URLRequest] = []
  private var index = 0
  init(_ pages: [JSONValue]) { self.pages = pages }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    requests.append(request)
    let url = try #require(request.url)
    let body: JSONValue
    if url.lastPathComponent == "UserByRestId" {
      let variables = try #require(
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first {
          $0.name == "variables"
        }?.value)
      let id = try #require(try JSONValue.parse(Data(variables.utf8)).at(["userId"])?.stringValue)
      body = .object(["user": .object(["result": ProfileTimelineWire.user(id)])])
    } else if url.lastPathComponent == "ListByRestId",
      let header = pages.first(where: { $0.at(["list", "id_str"]) != nil })
    {
      // A list's header is read beside its posts; it takes its own page.
      body = header
    } else {
      let posts = pages.filter { $0.at(["list", "id_str"]) == nil }
      let available = posts.isEmpty ? pages : posts
      body = available[min(index, available.count - 1)]
      index += 1
    }
    return NetworkResponse(
      url: url, status: 200, body: try JSONEncoder().encode(JSONValue.object(["data": body])))
  }
}
