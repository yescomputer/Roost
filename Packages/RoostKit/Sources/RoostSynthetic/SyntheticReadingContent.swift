#if DEBUG
  import RoostPlatform
  import Foundation
  import RoostIdentity

  nonisolated enum SyntheticReadingContent {
    static func attach(to base: JSONValue, summaryOnly: Bool, longArticle: Bool = false)
      -> JSONValue
    {
      // Reserved IDs and hosts; this is UI regression material, never a remote response.
      let article = #"""
        {"article_results":{"result":{"rest_id":"900060","title":"Synthetic public article",
          "preview_text":"Synthetic summary.","media_entities":[],"content_state":{"entityMap":[],
          "blocks":[{"type":"header-two","text":"Reading heading"},
          {"type":"unstyled","text":"The entire article remains readable. ARTICLE_END"},
          {"type":"unordered-list-item","text":"A list item"}]}}}}
        """#
      let note = #"""
        {"note":{"rest_id":"900061"},"title":"Context provided by readers",
          "destinationUrl":"https://x.com/i/birdwatch/n/900061",
          "subtitle":{"text":"Synthetic context source","entities":[{"fromIndex":18,"toIndex":24,
            "ref":{"type":"TimelineUrl","urlType":"ExternalUrl","url":"https://example.invalid/source"}}]},
          "footer":{"text":"Context is written by readers. Ratings are not supplied here."}}
        """#
      let decoder = JSONDecoder()
      var envelope = base.objectValue ?? [:]
      var value = envelope["result"]?.objectValue ?? [:]
      var parsed = try! decoder.decode(JSONValue.self, from: Data(article.utf8))
      if longArticle,
        var result = parsed.at(["article_results", "result"])?.objectValue,
        var state = result["content_state"]?.objectValue,
        var blocks = state["blocks"]?.arrayValue
      {
        blocks += (0..<12).map { index in
          .object([
            "type": .string("unstyled"),
            "text": .string(
              "Section paragraph \(index + 1). A long article keeps its original order while the contents menu offers a direct route to another heading."
            ),
          ])
        }
        blocks.append(
          .object([
            "type": .string("atomic"),
            "text": .string(" "),
            "entityRanges": .array([
              .object(["key": .integer(0), "offset": .integer(0), "length": .integer(1)])
            ]),
          ]))
        blocks += (12..<30).map { index in
          .object([
            "type": .string("unstyled"),
            "text": .string(
              "Section paragraph \(index + 1). A long article keeps its original order while the contents menu offers a direct route to another heading."
            ),
          ])
        }
        blocks += [
          .object(["type": .string("header-two"), "text": .string("Later section")]),
          .object([
            "type": .string("unstyled"), "text": .string("The final section. ARTICLE_NAV_END"),
          ]),
        ]
        state["entityMap"] = .array([
          .object([
            "key": .string("0"),
            "value": .object([
              "type": .string("TWEET"),
              "mutability": .string("IMMUTABLE"),
              "data": .object(["tweetId": .string("800001")]),
            ]),
          ])
        ])
        state["blocks"] = .array(blocks)
        result["content_state"] = .object(state)
        result["rest_id"] = .string("900062")
        parsed = .object(["article_results": .object(["result": .object(result)])])
      }
      if summaryOnly, var result = parsed.at(["article_results", "result"])?.objectValue {
        result.removeValue(forKey: "content_state")
        parsed = .object(["article_results": .object(["result": .object(result)])])
      }
      value["article"] = parsed
      if !summaryOnly {
        value["has_birdwatch_notes"] = .bool(true)
        value["birdwatch_pivot"] = try! decoder.decode(JSONValue.self, from: Data(note.utf8))
      }
      envelope["result"] = .object(value)
      return .object(envelope)
    }
  }
#endif
