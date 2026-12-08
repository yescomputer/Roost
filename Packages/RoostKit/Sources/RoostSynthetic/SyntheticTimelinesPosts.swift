#if DEBUG
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import RoostProtocol
  import Synchronization

  nonisolated extension SyntheticTimelines {
    static func user(_ user: User) -> JSONValue {
      .object([
        "result": .object([
          "__typename": .string("User"), "rest_id": .string(user.id),
          "core": .object([
            "name": .string(user.name), "screen_name": .string(user.username),
            "created_at": .string("Mon Oct 05 12:00:00 +0000 2026"),
          ]),
          "location": .object(["location": .string("上海 · Oslo")]),
          "website": .object(["url": .string("https://example.invalid/roost")]),
          "privacy": .object(["protected": .bool(false)]),
          "profile_bio": .object(["description": .string(user.bio)]),
          "relationship_counts": .object([
            "followers": .integer(user.followers), "following": .integer(user.following),
          ]),
          "tweet_counts": .object(["tweets": .integer(user.posts)]),
          // The test account follows none of the synthetic users at first.
          "relationship_perspectives": .object([
            "following": .bool(false), "followed_by": .bool(false), "blocking": .bool(false),
            "muting": .bool(false),
          ]),
        ])
      ])
    }

    static func post(
      _ id: String, by author: User, text: String, likes: Int64, minutesAgo: Int64,
      quote: JSONValue? = nil, media: [JSONValue] = [], translation: String? = nil,
      card: JSONValue? = nil, replies: Int64 = 2, replyTo: String? = nil
    ) -> JSONValue {
      // As on X, a post says whether it can be translated; only one that brings X's
      // translation can, so translations shown by default leave the other posts' text alone.
      var body: [String: JSONValue] = [
        "__typename": .string("Tweet"), "rest_id": .string(id), "is_translatable": .bool(false),
        "legacy": .object(["conversation_id_str": .string(id)]),
        "details": .object([
          "full_text": .string(text), "created_at_ms": .integer(created - minutesAgo * 60_000),
        ]),
        "core": .object(["user_results": user(author)]),
        "counts": .object([
          "favorite_count": .integer(likes), "retweet_count": .integer(likes / 3),
          "reply_count": .integer(replies),
        ]),
        "perspective": .object([
          "favorited": .bool(false), "retweeted": .bool(false), "bookmarked": .bool(false),
        ]),
      ]
      if let replyTo {
        body["legacy"] = .object([
          "conversation_id_str": .string(replyTo), "in_reply_to_status_id_str": .string(replyTo),
        ])
      }
      if DevelopmentLaunchArguments.current.contains("--roost-synthetic-reading-preferences") {
        if id == "800001" { body["views"] = .object(["count": .string("0")]) }
        if id == "800002" { body["views"] = .object(["count": .string("123456789")]) }
      }
      if ["800001", "799999"].contains(id) {
        body["edit_control"] = .object([
          "edit_tweet_ids": .array([.string("799999"), .string("800001")])
        ])
      }
      if let quote { body["quoted_tweet_results"] = quote }
      if let card { body["card"] = card }
      // X's own translation into the account's language, as it comes with some posts.
      if let translation {
        body["is_translatable"] = .bool(true)
        body["grok_translated_post_with_availability"] = .object([
          "is_available": .bool(true),
          "data": .object([
            "translation": .string(translation), "source_language": .string("ja"),
            "destination_language": .string("en"), "entities": .object([:]),
          ]),
        ])
      }
      if !media.isEmpty { body["extended_entities"] = .object(["media": .array(media)]) }
      if id == "800004",
        DevelopmentLaunchArguments.current.contains("--roost-synthetic-media-warning")
      {
        body.removeValue(forKey: "__typename")
        return .object([
          "result": .object([
            "__typename": .string("TweetWithVisibilityResults"), "tweet": .object(body),
            "mediaVisibilityResults": .object([
              "blurred_image_interstitial": .object([
                "title": .object(["text": .string("Content warning: Synthetic")]),
                "text": .object(["text": .string("Synthetic warning body")]),
              ])
            ]),
          ])
        ])
      }
      return .object(["result": .object(body)])
    }

    /// Media on the reserved `.invalid` host (RFC 6761): nothing can be fetched from it, and
    /// `SyntheticMediaFiles` answers saves locally.
    static let syntheticMedia: [JSONValue] = {
      let host = "https://roost-synthetic.invalid/media/"
      func item(_ id: String, type: String, alt: String, variants: [(String, String)]) -> JSONValue
      {
        .object([
          "id_str": .string(id), "type": .string(type), "ext_alt_text": .string(alt),
          "media_url_https": .string(host + id + ".png"),
          "original_info": .object(["width": .integer(1200), "height": .integer(800)]),
          "video_info": .object([
            "duration_millis": type == "video" ? .integer(90_000) : .null,
            "variants": .array(
              variants.map {
                .object(["content_type": .string($0.0), "url": .string(host + $0.1)])
              }),
          ]),
        ])
      }
      return [
        item("700001", type: "photo", alt: "Synthetic photo", variants: []),
        item(
          "700002", type: "animated_gif", alt: "Synthetic GIF",
          variants: [("video/mp4", "700002.mp4")]),
        // Only a streaming playlist: there is no file to keep.
        item(
          "700003", type: "video", alt: "Synthetic video",
          variants: [("application/x-mpegURL", "700003.m3u8")]),
      ]
    }()

    static var collectionMedia: [JSONValue] {
      (1...4).map { index in
        let id = "70004" + String(index)
        let twoVideos = DevelopmentLaunchArguments.current.contains(
          "--roost-synthetic-gallery-two-videos")
        let kind =
          index == 2 ? (twoVideos ? "video" : "animated_gif") : index == 3 ? "video" : "photo"
        var media: [String: JSONValue] = [
          "id_str": .string(id), "type": .string(kind),
          "ext_alt_text": .string("Collection item " + String(index)),
          "media_url_https": .string("https://roost-synthetic.invalid/media/" + id + ".png"),
          "original_info": .object(["width": .integer(64), "height": .integer(40)]),
        ]
        if kind != "photo" {
          media["video_info"] = .object([
            "variants": .array([
              .object([
                "content_type": .string("video/mp4"),
                "url": .string("https://roost-synthetic.invalid/media/" + id + ".mp4"),
              ])
            ])
          ])
        }
        return .object(media)
      }
    }

    static let posts: [String: JSONValue] = [
      "800070": post(
        "800070", by: author, text: "A post without replies.", likes: 0, minutesAgo: 1, replies: 0),
      "800071": post(
        "800071", by: author, text: "Reply counts do not guarantee visible replies.", likes: 0,
        minutesAgo: 1),
      "800072": post(
        "800072", by: author, text: "Replies may appear in another portion.", likes: 0,
        minutesAgo: 1),
      "800073": post(
        "800073", by: reader, text: "A visible reply in the next portion.", likes: 0, minutesAgo: 0,
        replies: 0, replyTo: "800072"),
      "800078": post(
        "800078", by: author, text: "Ancestor one in the synthetic conversation thread.",
        likes: 4, minutesAgo: 6, replies: 1),
      "800077": post(
        "800077", by: reader, text: "Ancestor two directly above the focal reply.",
        likes: 2, minutesAgo: 4, replies: 1, replyTo: "800078"),
      "800076": post(
        "800076", by: author,
        text: "Focal reply body readable immediately from timeline preheat.",
        likes: 5, minutesAgo: 2, replies: 1, replyTo: "800077"),
      "800079": post(
        "800079", by: reader, text: "Child reply below the focal reply after retry.",
        likes: 1, minutesAgo: 1, replies: 0, replyTo: "800076"),
      "800063": post(
        "800063", by: reader,
        text: (1...8).map { "Outer long synthetic line \($0) above a long quote." }.joined(
          separator: "\n"),
        likes: 6, minutesAgo: 3,
        quote: post(
          "800001", by: author,
          text: (1...10).map { "Quoted synthetic long line \($0) for in-place expansion." }.joined(
            separator: "\n"),
          likes: 12, minutesAgo: 10)),
      "800060": SyntheticReadingContent.attach(
        to: post(
          "800060", by: author,
          text: "Synthetic reading caption.", likes: 0, minutesAgo: 1), summaryOnly: false),
      "800062": SyntheticReadingContent.attach(
        to: post(
          "800062", by: author, text: "A long public article for local navigation.", likes: 0,
          minutesAgo: 1),
        summaryOnly: false, longArticle: true),
      "800061": SyntheticReadingContent.attach(
        to: post(
          "800061", by: author,
          text: "Synthetic summary caption.", likes: 0, minutesAgo: 1), summaryOnly: true),
      "800052": post(
        "800052", by: author, text: "A missing image stays explicit. END_MISSING", likes: 9,
        minutesAgo: 1,
        quote: .object([
          "result": .object([
            "__typename": .string("TweetUnavailable"),
            "rest_id": .string("800053"), "reason": .string("Deleted"),
          ])
        ]),
        media: [
          .object([
            "id_str": .string("700052"), "type": .string("photo"),
            "media_url_https": .string("https://roost-synthetic.invalid/media/missing.png"),
            "ext_alt_text": .string("Missing image description"),
          ])
        ]),
      "800050": post(
        "800050", by: author,
        text:
          "A complete sharing image. 完整正文 👩🏽‍💻 العربية\nOriginal text stays visible through its FINAL_END marker.",
        likes: 123, minutesAgo: 1,
        quote: post(
          "800051", by: reader, text: "Quoted original text 引用原文 QUOTE_END", likes: 42,
          minutesAgo: 2, media: [collectionMedia[3]]),
        media: collectionMedia),
      "800041": post(
        "800041", by: author, text: "Four local media items for gallery reading.", likes: 1,
        minutesAgo: 1, media: collectionMedia),
      "800040": post(
        "800040", by: author, text: "Which illustrated afternoon would you pick?", likes: 2,
        minutesAgo: 4, card: choiceImagePollCard(votable: true)),
      "800039": post(
        "800039", by: author, text: "Two illustrated ways to spend a quiet afternoon.", likes: 2,
        minutesAgo: 4, card: choiceImagePollCard()),
      "800033": post(
        "800033", by: author, text: "How would you spend a free afternoon?", likes: 2,
        minutesAgo: 4, card: pollCard(final: false, counts: [0, 0, 0, 0], votable: true)),
      "800034": post(
        "800034", by: author, text: "A poll whose reply is lost in transit.", likes: 2,
        minutesAgo: 4, card: pollCard(final: false, counts: [0, 0], votable: true)),
      "800030": post(
        "800030", by: author, text: "Four choices, with no counts supplied yet.", likes: 2,
        minutesAgo: 4, card: pollCard(final: false, counts: [nil, nil, nil, nil], longLabels: true)),
      "800031": post(
        "800031", by: author, text: "Four choices with final results.", likes: 2,
        minutesAgo: 4, card: pollCard(final: true, counts: [0, 0, 0, 0])),
      "800032": post(
        "800032", by: author, text: "Four choices with counts before the deadline.", likes: 2,
        minutesAgo: 4, card: pollCard(final: false, counts: [0, 0, 0, 0])),
      "800027": post(
        "800027", by: author, text: "Three choices, with no counts supplied yet.", likes: 2,
        minutesAgo: 4, card: pollCard(final: false, counts: [nil, nil, nil], longLabels: true)),
      "800028": post(
        "800028", by: author, text: "Three choices with final results.", likes: 2,
        minutesAgo: 4, card: pollCard(final: true, counts: [0, 0, 0])),
      "800029": post(
        "800029", by: author, text: "Three choices with counts before the deadline.", likes: 2,
        minutesAgo: 4, card: pollCard(final: false, counts: [0, 0, 0])),
      "800023": post(
        "800023", by: author, text: "How would you spend a quiet afternoon?", likes: 2,
        minutesAgo: 4, card: pollCard(final: false, counts: [nil, nil])),
      "800024": post(
        "800024", by: author, text: "This poll ended without any votes.", likes: 2,
        minutesAgo: 4, card: pollCard(final: true, counts: [0, 0])),
      "800025": post(
        "800025", by: author, text: "The afternoon poll results are in.", likes: 2,
        minutesAgo: 4, card: pollCard(final: true, counts: [7, 3], longLabels: true)),
      "800026": post(
        "800026", by: author, text: "This poll has only part of its results available.", likes: 2,
        minutesAgo: 4, card: pollCard(final: nil, counts: [2, nil], deadline: false)),
      "800020": post(
        "800020", by: author, text: "A link with a large preview image.", likes: 2, minutesAgo: 4,
        card: linkCard(
          name: "summary_large_image", target: "https://x.com/i/status/800001", image: true)),
      "800021": post(
        "800021", by: author, text: "This preview has no image.", likes: 2, minutesAgo: 4,
        card: linkCard(name: "summary", target: "https://example.invalid/notes/walk")),
      "800022": post(
        "800022", by: author, text: "An unsupported card still provides a web link.", likes: 2,
        minutesAgo: 4,
        card: linkCard(name: "synthetic_unknown", target: "https://x.com/i/status/800003")),
      "800001": post(
        "800001", by: author,
        text: "Welcome to Roost. This is local synthetic data; no request is sent to X.", likes: 12,
        minutesAgo: 30),
      "800002": post(
        "800002", by: reader, text: "Quoting a synthetic post.", likes: 4, minutesAgo: 20,
        quote: post(
          "800001", by: author,
          text: "Welcome to Roost. This is local synthetic data; no request is sent to X.",
          likes: 12, minutesAgo: 30)),
      "800003": post(
        "800003", by: author, text: "A third synthetic post for keyboard reading.", likes: 30,
        minutesAgo: 10),
      // Reached only by its link, so the timelines above keep their layout.
      "800004": post(
        "800004", by: author, text: "A synthetic post with a photo, a GIF and a video.", likes: 8,
        minutesAgo: 5, media: syntheticMedia),
      "800074": post(
        "800074", by: reader, text: "A photo with a stated person.", likes: 0,
        minutesAgo: 5,
        media: [
          .object([
            "id_str": .string("700074"), "type": .string("photo"),
            "media_url_https": .string("https://roost-synthetic.invalid/media/700001.png"),
            "original_info": .object(["width": .integer(1200), "height": .integer(800)]),
            "features": .object([
              "all": .object([
                "tags": .array([
                  .object([
                    "type": .string("user"), "user_id": .string("900001"),
                    "name": .string("Roost Synthetic"), "screen_name": .string("roost_synthetic"),
                  ])
                ])
              ])
            ]),
          ])
        ]),
      "800075": post(
        "800075", by: reader, text: "A video with its stated source post.", likes: 0,
        minutesAgo: 5,
        media: [
          .object([
            "id_str": .string("700075"), "type": .string("video"),
            "media_url_https": .string("https://roost-synthetic.invalid/media/700035.png"),
            "original_info": .object(["width": .integer(64), "height": .integer(32)]),
            "video_info": .object([
              "variants": .array([
                .object([
                  "content_type": .string("video/mp4"),
                  "url": .string("https://roost-synthetic.invalid/media/700035.mp4"),
                ])
              ])
            ]),
            "source_status_id_str": .string("800035"), "source_user_id_str": .string("900001"),
            "source_user_results": .object([
              "result": .object(["core": .object(["screen_name": .string("roost_synthetic")])])
            ]),
          ])
        ]),
      // A separate direct-video sample preserves the playlist-only refusal sample above.
      "800035": post(
        "800035", by: author, text: "A synthetic post with a direct video file.", likes: 0,
        minutesAgo: 5,
        media: [
          .object([
            "id_str": .string("700035"), "type": .string("video"),
            "ext_alt_text": .string("Synthetic direct video"),
            "media_url_https": .string("https://roost-synthetic.invalid/media/700035.png"),
            "original_info": .object(["width": .integer(64), "height": .integer(32)]),
            "video_info": .object([
              "variants": .array([
                .object([
                  "content_type": .string("video/mp4"),
                  "url": .string("https://roost-synthetic.invalid/media/700035.mp4"),
                ])
              ])
            ]),
          ])
        ]),
      // Reached only by its link: the first test account's own post, which it may delete.
      "800006": post(
        "800006", by: account, text: "A synthetic post of the test account's own.", likes: 1,
        minutesAgo: 2),
      // Also reached only by its link: a post that brings X's translation with it.
      "800005": post(
        "800005", by: reader, text: "今日は新しい合成データで Roost を試しました。", likes: 3,
        minutesAgo: 3, translation: "Tried Roost with new synthetic data today."),
    ]

    /// Public-shape, reserved-host fixture. Choice counters outside choice_count do not add rows.
  }
#endif
