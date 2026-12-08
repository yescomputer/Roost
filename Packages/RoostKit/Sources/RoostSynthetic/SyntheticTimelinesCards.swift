#if DEBUG
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import RoostProtocol
  import Synchronization

  nonisolated extension SyntheticTimelines {
    static func choiceImagePollCard(votable: Bool = false) -> JSONValue {
      func string(_ key: String, _ value: String) -> JSONValue {
        .object([
          "key": .string(key),
          "value": .object([
            "type": .string("STRING"), "string_value": .string(value),
          ]),
        ])
      }
      var bindings: [JSONValue] = [
        string("choice_count", votable ? "4" : "2"),
        string("choice1_label", "A long walk by the water, watching the birds before heading home"),
        string("choice2_label", "A quiet afternoon with a good book and a warm cup of tea"),
        string("choice3_count", "0"), string("choice4_count", "0"),
        string("card_url", "https://x.com/i/status/\(votable ? "800040" : "800039")"),
        string("duration_minutes", "5"), string("end_datetime_utc", "2099-10-04T08:00:00Z"),
        string("api", "capi://passthrough/1"),
      ]
      if votable {
        bindings += [
          string("choice1_count", "0"), string("choice2_count", "0"),
          string("choice3_label", "Cooking something new"),
          string("choice4_label", "Visiting a small museum"),
        ]
        bindings.append(
          .object([
            "key": .string("counts_are_final"),
            "value": .object(["type": .string("BOOLEAN"), "boolean_value": .bool(false)]),
          ]))
      }
      for number in 1...(votable ? 4 : 2) {
        for suffix in ["", "_large"] {
          bindings.append(
            .object([
              "key": .string("choice\(number)_image\(suffix)"),
              "value": .object([
                "type": .string("IMAGE"),
                "image_value": .object([
                  "url": .string("https://roost-synthetic.invalid/media/choice\(number).png"),
                  "width": .integer(160), "height": .integer(160),
                ]),
              ]),
            ]))
        }
      }
      return .object([
        "legacy": .object([
          "name": .string("1906814671912599552:poll_choice_images"),
          "url": .string(
            votable ? "card://synthetic-votable-choice-images" : "card://synthetic-choice-images"),
          "binding_values": .array(bindings),
        ])
      ])
    }

    static func pollCard(
      final: Bool?, counts: [Int?], longLabels: Bool = false, deadline: Bool = true,
      votable: Bool = false
    ) -> JSONValue {
      func string(_ key: String, _ text: String) -> JSONValue {
        .object([
          "key": .string(key),
          "value": .object([
            "type": .string("STRING"), "string_value": .string(text),
          ]),
        ])
      }
      var bindings = [
        string(
          "choice1_label",
          longLabels
            ? "Take a long walk beside the water and stop to watch the birds before heading home"
            : "A walk outside"),
        string(
          "choice2_label",
          longLabels
            ? "Stay at home with a good book, a cup of tea, and enough time to finish another chapter"
            : "A quiet afternoon at home"),
        string("card_url", "https://x.com/i/status/800001"), string("duration_minutes", "5"),
      ]
      if votable { bindings.append(string("api", "capi://passthrough/1")) }
      if counts.count >= 3 {
        bindings.append(
          string(
            "choice3_label",
            longLabels
              ? "Meet a friend for coffee and catch up on the little things we never have time to talk about"
              : "Coffee with a friend"))
      }
      if counts.count == 4 {
        bindings.append(
          string(
            "choice4_label",
            longLabels
              ? "Watch a film at home and leave enough time afterwards to talk about the ending"
              : "A film at home"))
      }
      if let final {
        bindings.append(
          .object([
            "key": .string("counts_are_final"),
            "value": .object([
              "type": .string("BOOLEAN"), "boolean_value": .bool(final),
            ]),
          ]))
      }
      if deadline {
        bindings.append(
          string(
            "end_datetime_utc",
            final == true
              ? "2026-10-02T08:00:00Z" : "2099-10-02T08:00:00Z"))
      }
      for (index, count) in counts.enumerated() {
        if let count { bindings.append(string("choice\(index + 1)_count", String(count))) }
      }
      return .object([
        "legacy": .object([
          "name": .string("poll\(counts.count)choice_text_only"),
          "url": .string("card://synthetic-poll"),
          "binding_values": .array(bindings),
        ])
      ])
    }

    static func linkCard(name: String, target: String, image: Bool = false) -> JSONValue {
      func string(_ key: String, _ text: String) -> JSONValue {
        .object([
          "key": .string(key),
          "value": .object([
            "type": .string("STRING"), "string_value": .string(text),
          ]),
        ])
      }
      var bindings = [
        string("title", "A walk beside the water"),
        string(
          "description", "Notes from a quiet afternoon outside, with time to pause along the way."),
        string("card_url", target),
      ]
      if image {
        bindings.append(
          .object([
            "key": .string("summary_photo_image_large"),
            "value": .object([
              "type": .string("IMAGE"),
              "image_value": .object([
                "url": .string("https://roost-synthetic.invalid/cards/landscape.png"),
                "width": .integer(1200), "height": .integer(600),
                "alt": .string("Trees reflected in the water"),
              ]),
            ]),
          ]))
      }
      return .object([
        "legacy": .object([
          "name": .string(name), "url": .string(target), "binding_values": .array(bindings),
        ])
      ])
    }

    static var homeEntries: [HomeEntry] {
      var entries = [("800001", author.id), ("800002", reader.id), ("800003", author.id)]
      if DevelopmentLaunchArguments.current.contains("--roost-synthetic-media-collection") {
        entries.insert(("800041", author.id), at: 0)
      }
      if DevelopmentLaunchArguments.current.contains("--roost-synthetic-post-image") {
        entries.insert(("800050", author.id), at: 0)
      }
      if DevelopmentLaunchArguments.current.contains("--roost-synthetic-gallery") {
        entries.insert(("800004", author.id), at: 0)
      }
      if DevelopmentLaunchArguments.current.contains("--roost-synthetic-detail-retry") {
        entries.insert(("800076", author.id), at: 0)
      }
      return entries.enumerated().map {
        index, item in
        HomeEntry(
          author: item.1,
          entry: .object([
            "entry_id": .string("post-" + item.0),
            "sort_index": .string(String(9_000 - index)),
            "content": .object([
              "__typename": .string("TimelineTimelineItem"),
              "content": .object([
                "__typename": .string("TimelineTweet"), "tweet_results": posts[item.0] ?? .null,
              ]),
            ]),
          ]))
      }
    }

    /// Same original, distinct event IDs and actors. Only the owner's event is canceled.
    static var repostEntries: [JSONValue] {
      guard var original = posts["800001"]?.objectValue,
        var body = original["result"]?.objectValue
      else { return [] }
      var perspective = body["perspective"]?.objectValue ?? [:]
      perspective["retweeted"] = .bool(true)
      body["perspective"] = .object(perspective)
      original["result"] = .object(body)
      let value = JSONValue.object(original)
      func entry(_ id: String, actor: User?, sort: Int) -> JSONValue {
        var result = value
        if let actor,
          var wrapper = post(id, by: actor, text: "", likes: 0, minutesAgo: 0).objectValue,
          var outer = wrapper["result"]?.objectValue
        {
          outer["legacy"] = .object(["retweeted_status_result": value])
          wrapper["result"] = .object(outer)
          result = .object(wrapper)
        }
        return .object([
          "entry_id": .string("post-" + id), "sort_index": .string(String(sort)),
          "content": .object([
            "__typename": .string("TimelineTimelineItem"),
            "content": .object(["__typename": .string("TimelineTweet"), "tweet_results": result]),
          ]),
        ])
      }
      return [
        entry("810001", actor: account, sort: 9000), entry("800001", actor: nil, sort: 8999),
        entry("810002", actor: reader, sort: 8998),
      ]
    }

    /// Three posts newer than the fixed ones, newest first.
    static let newerEntries: [JSONValue] = (1...3).reversed().map { index in
      let id = String(800_010 + index)
      return .object([
        "entry_id": .string("post-" + id), "sort_index": .string(String(9_000 + index)),
        "content": .object([
          "__typename": .string("TimelineTimelineItem"),
          "content": .object([
            "__typename": .string("TimelineTweet"),
            "tweet_results": post(
              id, by: reader,
              text: "A newer synthetic post \(index) that arrived after the first read.",
              likes: Int64(index), minutesAgo: 0),
          ]),
        ]),
      ])
    }

    static func postEntry(_ id: String, sort: Int) -> JSONValue {
      .object([
        "entry_id": .string("post-" + id), "sort_index": .string(String(sort)),
        "content": .object([
          "__typename": .string("TimelineTimelineItem"),
          "content": .object([
            "__typename": .string("TimelineTweet"), "tweet_results": posts[id] ?? .null,
          ]),
        ]),
      ])
    }

    static let gapEntry: JSONValue = .object([
      "entry_id": .string("cursor-gap-synthetic"), "sort_index": .string("8500"),
      "content": .object([
        "__typename": .string("TimelineTimelineCursor"), "value": .string("synthetic-gap"),
        "cursor_type": .string("Gap"),
      ]),
    ])

    /// A generated post below the three fixed ones, alternating authors and adding a quote to
    /// every fifth post so rows have different heights.
    static func generatedEntry(_ index: Int) -> JSONValue {
      let id = String(810_000 + index)
      let longPosts = DevelopmentLaunchArguments.current.contains(
        "--roost-synthetic-long-home-posts")
      let text: String
      if longPosts, index % 4 == 1 {
        let lines = (1...11).map { "Long synthetic line \($0) for post \(index + 1)." }
          .joined(separator: "\n")
        text =
          "Generated synthetic post \(index + 1) for scrolling.\n\(lines)\nLONG_END_\(index + 1)"
      } else {
        text =
          "Generated synthetic post \(index + 1) for scrolling. "
          + String(repeating: "Roost keeps reading smooth. ", count: 1 + index % 4)
      }
      return .object([
        "entry_id": .string("post-" + id),
        "sort_index": .string(String(8_000 - index)),
        "content": .object([
          "__typename": .string("TimelineTimelineItem"),
          "content": .object([
            "__typename": .string("TimelineTweet"),
            "tweet_results": post(
              id, by: index % 2 == 0 ? author : reader, text: text, likes: Int64(index),
              minutesAgo: Int64(40 + index),
              quote: index % 5 == 0 ? posts["800001"] : nil),
          ]),
        ]),
      ])
    }

    static func generatedFollowingEntry(_ index: Int) -> JSONValue {
      let id = String(820_000 + index)
      let text =
        "Following synthetic post \(index + 1) for scrolling. "
        + String(repeating: "Following stays anchored. ", count: 1 + index % 3)
      return .object([
        "entry_id": .string("following-" + id),
        "sort_index": .string(String(7_000 - index)),
        "content": .object([
          "__typename": .string("TimelineTimelineItem"),
          "content": .object([
            "__typename": .string("TimelineTweet"),
            "tweet_results": post(
              id, by: index % 2 == 0 ? reader : author, text: text, likes: Int64(index + 2),
              minutesAgo: Int64(50 + index)),
          ]),
        ]),
      ])
    }

  }
#endif
