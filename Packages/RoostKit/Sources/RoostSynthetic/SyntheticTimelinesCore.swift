#if DEBUG
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import RoostProtocol
  import RoostText
  import Synchronization

  /// The synthetic data set. Every identifier and name is local test data.
  nonisolated enum SyntheticTimelines {
    struct Page: Sendable {
      let shape: TimelineResponseShape
      var payload: JSONValue
      /// A list's or community's page header, read before its posts when the page refreshes.
      var header: JSONValue?
      var headerShape: TimelineResponseShape = .listHeader
      var challenged = false
      /// The first read of this page in a launch fails like a server error.
      var failsOnce: String?
    }

    struct User {
      let id, name, username, bio: String
      let followers, following, posts: Int64
    }

    static let profile: NormalizationProfile = {
      do {
        return try NormalizationProfile(
          name: "synthetic", version: 1, timelinePath: ["synthetic", "timeline"],
          indexUnit: .utf16)
      } catch { preconditionFailure("The synthetic normalization profile is invalid.") }
    }()

    static let author = User(
      id: "900001", name: "Roost Synthetic", username: "roost_synthetic",
      bio: "Synthetic profile for local UI tests.", followers: 1234, following: 56,
      posts: 2048)
    static let reader = User(
      id: "900002", name: "Synthetic Reader", username: "roost_reader",
      bio: "A second synthetic profile.", followers: 42, following: 7, posts: 18)
    /// The one name and handle of a synthetic person, wherever a synthetic source mentions them.
    static func person(_ id: String) -> User? { [author, reader].first { $0.id == id } }
    /// The first local test account ("100001"), so one post is the account's own.
    static let account = User(
      id: "100001", name: "Synthetic Account", username: "roost_account",
      bio: "The local test account.", followers: 3, following: 2, posts: 1)
    static let secondAccount = User(
      id: "100002", name: "Synthetic Account Two", username: "roost_account_two",
      bio: "The second local test account.", followers: 0, following: 1, posts: 0)

    static func postingUser(_ id: String) -> User {
      [account, secondAccount, author, reader].first { $0.id == id }
        ?? User(
          id: id, name: "Synthetic Account", username: "roost_account_" + id,
          bio: "Local test account", followers: 0, following: 0, posts: 1)
    }

    static func postResult(_ id: String) -> JSONValue? { posts[id]?.at(["result"]) }

    static func createdPollPost(
      _ id: String, text: String, card: CreatedPollCard, owner: AccountRef
    ) -> JSONValue {
      func string(_ key: String, _ value: String) -> JSONValue {
        .object([
          "key": .string(key),
          "value": .object([
            "type": .string("STRING"), "string_value": .string(value),
          ]),
        ])
      }
      var bindings = [
        string("card_url", "https://x.com/i/status/" + id),
        string("duration_minutes", String(card.input.durationMinutes)),
        string("end_datetime_utc", "2099-10-04T08:00:00Z"),
      ]
      if card.input.choiceImageMediaIDs != nil {
        bindings.append(string("choice_count", String(card.input.labels.count)))
      }
      for (index, label) in card.input.labels.enumerated() {
        let n = index + 1
        bindings += [string("choice\(n)_label", label), string("choice\(n)_count", "0")]
        if card.input.choiceImageMediaIDs != nil {
          bindings.append(
            .object([
              "key": .string("choice\(n)_image_large"),
              "value": .object([
                "type": .string("IMAGE"),
                "image_value": .object([
                  "url": .string("https://roost-synthetic.invalid/media/choice\(n).png"),
                  "width": .integer(160), "height": .integer(160),
                ]),
              ]),
            ]))
        }
      }
      return .object([
        "__typename": .string("Tweet"), "rest_id": .string(id), "is_translatable": .bool(false),
        "details": .object(["full_text": .string(text)]),
        "core": .object(["user_results": user(postingUser(owner.id.userID))]),
        "card": .object([
          "legacy": .object([
            "name": .string(
              card.input.choiceImageMediaIDs == nil
                ? "poll\(card.input.labels.count)choice_text_only"
                : "1906814671912599552:poll_choice_images"),
            "url": .string(card.cardURI), "binding_values": .array(bindings),
          ])
        ]),
      ])
    }

    static func isForYou(_ query: QueryIdentity) -> Bool {
      query.timeline == .home && query.sort != "latest"
    }

    /// `newPosts` puts the newer posts above the rest of For You.

    static let topics: [JSONValue] = [
      .object([
        "__typename": .string("TagPinnedTimeline"), "tag": .string("synthetic-ai"),
        "name": .string("Artificial Intelligence"), "tab_label": .string("AI"),
      ]),
      .object([
        "__typename": .string("TagPinnedTimeline"), "tag": .string("synthetic-software"),
        "name": .string("Software Development"), "tab_label": .string("Software"),
      ]),
    ]

    /// The management directory omits ownership/follow and community membership details.
    /// These candidates are distinct from the initially pinned list and community.
    static let pinnable: [JSONValue] =
      [
        .object([
          "__typename": .string("ListPinnedTimeline"),
          "list": .object([
            "default_banner_media": .object([:]),
            "id": .string("TGlzdDo3MDAwMDI="), "rest_id": .string("700002"),
            "mode": .string("Private"), "name": .string("Private Synthetic List"),
          ]),
        ]),
        .object([
          "__typename": .string("CommunityPinnedTimeline"),
          "community_results": .object([
            "result": .object([
              "__typename": .string("Community"),
              "custom_banner_media": .object([:]), "default_banner_media": .object([:]),
              "id": .string("Q29tbXVuaXR5OjYwMDAwMg=="), "rest_id": .string("600002"),
              "name": .string("Second Synthetic Community"),
            ])
          ]),
        ]),
      ] + topics

    struct HomeEntry {
      let author: String
      let entry: JSONValue
    }

    static let created: Int64 = 1_760_000_000_000

    static let lists: [JSONValue] = [
      .object([
        "id_str": .string("700001"), "name": .string("Synthetic List"),
        "description": .string("A local test list."),
        "accessibility": .string("Public"), "member_count": .integer(3),
        "subscriber_count": .integer(1234), "following": .bool(true),
        "owner_results": .object([
          "result": .object([
            "rest_id": .string(author.id),
            "core": .object(["screen_name": .string(author.username)]),
          ])
        ]),
      ]),
      .object([
        "id_str": .string("700002"), "name": .string("Private Synthetic List"),
        "accessibility": .string("Private"),
        "member_count": .integer(1),
        "following": .bool(false),
        "owner_results": .object([
          "result": .object([
            "rest_id": .string(account.id),
            "core": .object(["screen_name": .string(account.username)]),
          ])
        ]),
      ]),
    ]

    static func userEntries(_ people: [User]) -> [JSONValue] {
      people.enumerated().map { index, person in
        .object([
          "entryId": .string("user-" + person.id), "sortIndex": .string(String(100 - index)),
          "content": .object([
            "__typename": .string("TimelineTimelineItem"),
            "itemContent": .object([
              "__typename": .string("TimelineUser"), "user_results": Self.user(person),
            ]),
          ]),
        ])
      }
    }

    /// Public lists by other people that the account does not follow.
    static let discoveryLists: [JSONValue] = [
      .object([
        "id_str": .string("700011"), "name": .string("Swift Developers"),
        "description": .string("People who write about Swift."),
        "mode": .string("Public"), "member_count": .integer(42),
        "subscriber_count": .integer(5_120), "following": .bool(false),
        "user_results": .object([
          "result": .object([
            "__typename": .string("User"), "rest_id": .string(reader.id),
            "core": .object(["screen_name": .string(reader.username)]),
          ])
        ]),
      ]),
      .object([
        "id_str": .string("700012"), "name": .string("Design Notes"),
        "mode": .string("Public"), "member_count": .integer(12),
        "subscriber_count": .integer(310), "following": .bool(false),
        "user_results": .object([
          "result": .object([
            "__typename": .string("User"), "rest_id": .string(author.id),
            "core": .object(["screen_name": .string(author.username)]),
          ])
        ]),
      ]),
    ]

    static func listEntry(_ list: JSONValue, sort: Int) -> JSONValue {
      .object([
        "entry_id": .string("list-" + (list.at(["id_str"])?.stringValue ?? "")),
        "sort_index": .string(String(sort)),
        "content": .object([
          "__typename": .string("TimelineTimelineItem"),
          "content": .object(["__typename": .string("TimelineTwitterList"), "list": list]),
        ]),
      ])
    }

    /// A detail-only approval fixture; default joined-community lists remain unchanged.
    static let approvalCommunity: JSONValue = .object([
      "rest_id": .string("600003"), "name": .string("Synthetic Approval Community"),
      "member_count": .integer(12), "role": .string("NonMember"),
      "description": .string("A community with moderator approval."),
      "join_policy": .string("RestrictedJoinRequestsRequireModeratorApproval"),
      "question": .string("What would you like to discuss?"),
      "actions": .object([
        "join_action_result": .object([
          "__typename": .string("CommunityJoinActionUnavailable"),
          "reason": .string("ViewerRequestRequired"),
        ])
      ]),
      "rules": .array([
        .object([
          "name": .string("Be kind"), "description": .string("Disagree without insults."),
        ])
      ]),
    ])

    static let communities: [JSONValue] = [
      .object([
        "rest_id": .string("600001"), "name": .string("Synthetic Community"),
        "member_count": .integer(1200), "role": .string("Member"),
        "description": .string("A local test community."), "join_policy": .string("Open"),
        "rules": .array([
          .object([
            "name": .string("Be kind"), "description": .string("Disagree without insults."),
          ])
        ]),
      ]),
      .object([
        "rest_id": .string("600002"), "name": .string("Second Synthetic Community"),
        "member_count": .integer(8),
      ]),
    ]

    static func urt(_ entries: [JSONValue]) -> JSONValue {
      wrap(
        .object([
          "instructions": .array([
            .object(["__typename": .string("TimelineAddEntries"), "entries": .array(entries)])
          ])
        ]))
    }

    static let notificationCursor: JSONValue = .object([
      "entryId": .string("notifications-bottom"), "sortIndex": .string("0"),
      "content": .object([
        "entryType": .string("TimelineTimelineCursor"), "cursorType": .string("Bottom"),
        "value": .string("synthetic-notifications-older"),
      ]),
    ])

    static let systemNotification: JSONValue = .object([
      "entryId": .string("synthetic-system-notification"), "sortIndex": .string("150"),
      "content": .object([
        "entryType": .string("TimelineTimelineItem"),
        "itemContent": .object([
          "itemType": .string("TimelineNotification"),
          "id": .string("synthetic-system-notification"),
          "notification_icon": .string("report_icon"),
          "timestamp_ms": .string("2001-01-01T00:00:00.125Z"),
          "rich_message": .object([
            "text": .string("Synthetic account safety message"), "entities": .array([]),
          ]),
          "template": .object(["from_users": .array([]), "target_objects": .array([])]),
          "notification_url": .object([
            "url": .string("https://example.invalid/safety"), "urlType": .string("ExternalUrl"),
          ]),
        ]),
      ]),
    ])

    static func notificationEntry(_ index: Int, sort: Int) -> JSONValue {
      .object([
        "entryId": .string("notification-\(index)"), "sortIndex": .string(String(sort)),
        "content": .object([
          "entryType": .string("TimelineTimelineItem"),
          "itemContent": .object([
            "__typename": .string("TimelineNotification"),
            "id": .string("synthetic-notification-\(index)"),
            "notification_icon": .string(index % 2 == 0 ? "heart_icon" : "retweet_icon"),
            "timestamp_ms": .string(
              Date(timeIntervalSince1970: Double(1_760_000_000 - index * 60)).ISO8601Format(
                .init(includingFractionalSeconds: true))),
            "template": .object([
              "__typename": .string("TimelineNotificationAggregateUserActions"),
              "from_users": .array([.object(["user_results": Self.user(reader)])]),
              "target_objects": .array([.object(["tweet_results": notificationTarget(index)])]),
            ]),
            "rich_message": .object([
              "text": .string(
                "Synthetic Reader \(index % 2 == 0 ? "liked" : "reposted") your post · \(index + 1)"
              ),
              "entities": .array([
                .object([
                  "from_index": .integer(0), "to_index": .integer(16),
                  "ref": .object([
                    "__typename": .string("TimelineRichTextUser"),
                    "user_results": .object(["rest_id": .string(reader.id)]),
                  ]),
                ])
              ]),
            ]),
          ]),
        ]),
      ])
    }

    /// Distinct targets keep pagination and unread fixtures from collapsing into two local
    /// groups. Grouping itself is exercised separately with intentionally matching events.
    static func notificationTarget(_ index: Int) -> JSONValue {
      post(
        String(830_000 + index), by: account,
        text: "Notification context post \(index + 1).", likes: 1, minutesAgo: Int64(index + 1))
    }

    static func notifications(_ entries: [JSONValue], boundary: String, ended: Bool = false)
      -> JSONValue
    {
      wrap(
        .object([
          "instructions": .array(
            [
              .object(["type": .string("TimelineAddEntries"), "entries": .array(entries)]),
              .object(["type": .string("TimelineClearEntriesUnreadState")]),
              .object([
                "type": .string("TimelineMarkEntriesUnreadGreaterThanSortIndex"),
                "sort_index": .string(boundary),
              ]),
            ]
              + (ended
                ? [
                  .object([
                    "type": .string("TimelineTerminateTimeline"), "direction": .string("Bottom"),
                  ])
                ] : []))
        ]))
    }

    static func wrap(_ timeline: JSONValue) -> JSONValue {
      .object(["synthetic": .object(["timeline": timeline])])
    }
  }
#endif
