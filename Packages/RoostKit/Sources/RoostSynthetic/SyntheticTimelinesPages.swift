#if DEBUG
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import RoostProtocol
  import Synchronization

  nonisolated extension SyntheticTimelines {
    static func page(
      for query: QueryIdentity, direction: LoadDirection, extraPosts: Int = 0,
      newPosts: Bool = false, reposts: Bool = false, refreshedDeletionQuote: Bool = false,
      refreshedInteractionQuote: Bool = false, emptyProfile: Bool = false,
      unreadNotifications: Bool = false, emptyBookmarkSearch: Bool = false,
      emptyBookmarkPage: Bool = false
    ) -> Page? {
      if emptyBookmarkPage, query.timeline == .bookmarks, query.child == nil {
        if direction == .refresh || direction == .prepend {
          return Page(
            shape: .urt,
            payload: urt([
              .object([
                "entryId": .string("SYNTHETIC-bookmarks-bottom"), "sortIndex": .string("0"),
                "content": .object([
                  "entryType": .string("TimelineTimelineCursor"), "cursorType": .string("Bottom"),
                  "value": .string("SYNTHETIC-bookmarks-next"),
                ]),
              ])
            ]))
        }
        if direction == .append {
          return Page(
            shape: .urt,
            payload: wrap(
              .object([
                "instructions": .array([
                  .object([
                    "type": .string("TimelineAddEntries"),
                    "entries": .array([postEntry("800001", sort: 100)]),
                  ]),
                  .object([
                    "type": .string("TimelineTerminateTimeline"), "direction": .string("Bottom"),
                  ]),
                ])
              ])))
        }
        return nil
      }
      if reposts, isForYou(query), direction == .refresh || direction == .prepend {
        return Page(
          shape: .urt, payload: urt((newPosts ? Array(newerEntries.prefix(1)) : []) + repostEntries)
        )
      }
      if query.timeline == .notifications {
        switch direction {
        case .refresh, .prepend:
          return Page(
            shape: .urtSnapshot,
            payload: notifications(
              (unreadNotifications ? [] : [systemNotification])
                + (0..<(unreadNotifications ? 16 : 8)).map {
                  notificationEntry($0, sort: (unreadNotifications ? 220 : 140) - $0 * 10)
                }
                + [notificationCursor],
              boundary: unreadNotifications ? "0" : "110"))
        case .append:
          return Page(
            shape: .urtSnapshot,
            payload: notifications(
              [
                notificationEntry(unreadNotifications ? 15 : 7, sort: 70),
                notificationEntry(unreadNotifications ? 16 : 8, sort: 60),
                notificationEntry(unreadNotifications ? 17 : 9, sort: 50),
              ], boundary: unreadNotifications ? "0" : "110", ended: true))
        default: return nil
        }
      }
      if query.timeline == .editHistory {
        guard query.owner == "800001", direction == .refresh,
          let latest = posts["800001"]?.at(["result"]),
          var older = post(
            "799999", by: author, text: "Welcome to Roost. An earlier version.", likes: 0,
            minutesAgo: 60
          ).at(["result"])?.objectValue
        else { return nil }
        older.removeValue(forKey: "__typename")
        let restrictions = [
          "QuoteTweet", "CopyLink", "Like", "VoteOnPoll", "AddToMoment", "PinToProfile",
          "ShareTweetVia", "React", "Embed", "Retweet", "SendViaDm", "AddToBookmarks",
          "HideCommunityTweet", "Reply", "ViewTweetActivity",
        ]
        let stale: JSONValue = .object([
          "__typename": .string("TweetWithVisibilityResults"), "tweet": .object(older),
          "limitedActionResults": .object([
            "limited_actions": .array(restrictions.map { .object(["action": .string($0)]) })
          ]),
        ])
        func module(_ id: String, _ value: JSONValue, _ sort: String) -> JSONValue {
          .object([
            "entryId": .string(id), "sortIndex": .string(sort),
            "content": .object([
              "__typename": .string("TimelineTimelineModule"),
              "items": .array([
                .object([
                  "entryId": .string(id + ":version"),
                  "item": .object([
                    "itemContent": .object([
                      "__typename": .string("TimelineTweet"),
                      "tweet_results": .object(["result": value]),
                    ])
                  ]),
                ])
              ]),
            ]),
          ])
        }
        return Page(
          shape: .editHistory,
          payload: wrap(
            .object([
              "instructions": .array([
                .object(["__typename": .string("TimelineClearCache")]),
                .object([
                  "__typename": .string("TimelineAddEntries"),
                  "entries": .array([
                    module("latestTweet", latest, "2"), module("staleTweets", stale, "1"),
                  ]),
                ]),
                .object([
                  "__typename": .string("TimelineTerminateTimeline"),
                  "direction": .string("TopAndBottom"),
                ]),
              ])
            ])))
      }
      if query.timeline == .postInteractions, let target = query.owner {
        if query.child == "quotes", direction == .refresh {
          let entries: [JSONValue]
          if let original = posts[target] {
            entries = [
              .object([
                "entryId": .string("quote-800064"), "sortIndex": .string("100"),
                "content": .object([
                  "__typename": .string("TimelineTimelineItem"),
                  "itemContent": .object([
                    "__typename": .string("TimelineTweet"),
                    "tweet_results": post(
                      "800064", by: reader, text: "A visible quote for the local directory.",
                      likes: 0, minutesAgo: 1, quote: original),
                  ]),
                ]),
              ])
            ]
          } else {
            entries = []
          }
          return Page(shape: .postInteractions, payload: urt(entries))
        }
        if (query.child == "reposts" && (direction == .refresh || direction == .append))
          || (query.child == "likes" && direction == .refresh)
        {
          let people = direction == .refresh ? [author] : [reader]
          var entries: [JSONValue] = people.map { person in
            .object([
              "entryId": .string("reposter-" + person.id), "sortIndex": .string("100"),
              "content": .object([
                "__typename": .string("TimelineTimelineItem"),
                "itemContent": .object([
                  "__typename": .string("TimelineUser"), "user_results": Self.user(person),
                ]),
              ]),
            ])
          }
          if direction == .refresh, query.child == "reposts" {
            // An authored unknown account-list item exercises the partial-content row.
            entries.append(
              .object([
                "entryId": .string("SYNTHETIC-unavailable-reposter"), "sortIndex": .string("50"),
                "content": .object([
                  "__typename": .string("TimelineTimelineItem"),
                  "itemContent": .object(["__typename": .string("SYNTHETIC-UnavailableAccount")]),
                ]),
              ]))
            entries.append(
              .object([
                "entryId": .string("repost-bottom"), "sortIndex": .string("0"),
                "content": .object([
                  "__typename": .string("TimelineTimelineCursor"),
                  "cursorType": .string("Bottom"), "value": .string("synthetic-repost-next"),
                ]),
              ]))
          }
          return Page(shape: .postInteractions, payload: urt(entries))
        }
        return nil
      }
      // Following has a gap between its newest and oldest posts. Filling it fails once, then
      // brings the post in between.
      if query.timeline == .home, query.sort == "latest" {
        switch direction {
        case .refresh, .prepend:
          let longFollowing =
            DevelopmentLaunchArguments.current.contains("--roost-synthetic-long-home-posts")
            ? (0..<extraPosts).map(generatedFollowingEntry) : []
          return Page(
            shape: .urt,
            payload: urt(
              [postEntry("800003", sort: 9_000), gapEntry, postEntry("800001", sort: 8_000)]
                + longFollowing))
        case .middle:
          return Page(
            shape: .urt, payload: urt([postEntry("800002", sort: 8_500)]),
            failsOnce: "following-gap")
        default:
          return Page(shape: .urt, payload: urt([]))
        }
      }
      if query.timeline == .post, query.owner == "800076",
        DevelopmentLaunchArguments.current.contains("--roost-synthetic-detail-retry")
      {
        return Page(
          shape: .urt,
          payload: urt([
            postEntry("800078", sort: 300),
            postEntry("800077", sort: 200),
            postEntry("800076", sort: 100),
            postEntry("800079", sort: 50),
          ]),
          failsOnce: "detail-retry-800076")
      }
      if query.timeline == .post, query.owner == "800072" {
        if direction == .append {
          return Page(shape: .urt, payload: urt([postEntry("800073", sort: 0)]))
        }
        let cursor: JSONValue = .object([
          "entry_id": .string("SYNTHETIC-replies-bottom"), "sort_index": .string("0"),
          "content": .object([
            "__typename": .string("TimelineTimelineCursor"), "cursor_type": .string("Bottom"),
            "value": .string("SYNTHETIC-replies-next"),
          ]),
        ])
        return Page(shape: .urt, payload: urt([postEntry("800072", sort: 100), cursor]))
      }
      // Every synthetic timeline fits in one page; older pages stay empty.
      guard direction == .refresh || direction == .prepend else {
        return Page(shape: .urt, payload: urt([]))
      }
      switch query.timeline {
      case .explore, .exploreSegment, .newsStory, .connectPeople:
        let rows: [JSONValue] =
          query.timeline == .exploreSegment && query.owner == "news"
          ? []
          : query.timeline == .exploreSegment && query.owner == "sports"
            ? SyntheticExplore.rows.filter { $0.at(["entryId"])?.stringValue == "SYNTHETIC-frame" }
            : query.timeline == .connectPeople
              ? [SyntheticExplore.users]
              : query.timeline == .newsStory
                ? homeEntries.map(\.entry)
                : SyntheticExplore.rows + homeEntries.map(\.entry)
        var root = urt(rows).objectValue ?? [:]
        if var synthetic = root["synthetic"]?.objectValue,
          var timeline = synthetic["timeline"]?.objectValue
        {
          timeline["responseObjects"] = .object([
            "feedbackActions": .array(SyntheticExplore.actions)
          ])
          synthetic["timeline"] = .object(timeline)
          root["synthetic"] = .object(synthetic)
        }
        return Page(shape: .urt, payload: .object(root))
      case .relationshipDirectory:
        guard query.owner == query.account.userID,
          ["blocked", "muted"].contains(query.child ?? ""), query.filter.isEmpty
        else { return nil }
        return Page(shape: .urt, payload: urt([]))
      case .home:
        return Page(
          shape: .urt,
          payload: urt(
            (newPosts ? newerEntries : [])
              + homeEntries.filter { entry in
                let id = entry.entry.at(["entry_id"])?.stringValue
                return !(query.excludedTopicIDs.contains("SYNTHETIC-SPORTS") && id == "post-800003")
                  && !(query.excludedTopicIDs.contains("SYNTHETIC-TECHNOLOGY")
                    && id == "post-800002")
              }.map(\.entry)
              + (0..<extraPosts).map(generatedEntry)))
      case .search:
        if query.filter == "SYNTHETIC-empty" { return Page(shape: .urt, payload: urt([])) }
        return Page(
          shape: .urt, payload: urt(homeEntries.map(\.entry) + (0..<extraPosts).map(generatedEntry))
        )
      case .bookmarks:
        if query.child == "search" {
          return Page(
            shape: .urt, payload: urt(emptyBookmarkSearch ? [] : homeEntries.map(\.entry)))
        }
        if extraPosts > 0 {
          return Page(shape: .urt, payload: urt((0..<extraPosts).map(generatedEntry)))
        }
        return Page(shape: .urt, payload: urt([]), challenged: true)
      case .likes:
        guard query.owner == query.account.userID, query.child == nil, query.filter.isEmpty,
          var payload = urt([postEntry("800001", sort: 9_000)]).objectValue
        else { return nil }
        payload["user"] = .object([
          "result": .object([
            "__typename": .string("User"), "rest_id": .string(query.account.userID),
          ])
        ])
        return Page(shape: .ownLikes, payload: .object(payload))
      case .post:
        // Deep-only deletion sample. Its changed quote body proves an actual refresh while
        // the synthetic server still returns the original's pre-deletion content.
        if query.owner == "800036" {
          return Page(
            shape: .singlePost,
            payload: wrap(
              post(
                "800036", by: reader,
                text: refreshedDeletionQuote
                  ? "A refreshed quote of the account's own synthetic post."
                  : "A quote of the account's own synthetic post.",
                likes: 0, minutesAgo: 1, quote: posts["800006"])))
        }
        if let id = query.owner, ["800037", "800038"].contains(id) {
          let original = id == "800037" ? "800001" : "800003"
          return Page(
            shape: .singlePost,
            payload: wrap(
              post(
                id, by: reader,
                text: id == "800038"
                  ? "A quote whose original refuses changes."
                  : refreshedInteractionQuote
                    ? "A refreshed quote of the welcome post."
                    : "A quote of the welcome post.",
                likes: 2, minutesAgo: 1, quote: posts[original])))
        }
        if let id = query.owner, let number = Int(id), (830_000..<830_010).contains(number) {
          return Page(shape: .singlePost, payload: wrap(notificationTarget(number - 830_000)))
        }
        guard let id = query.owner, let post = posts[id] else { return nil }
        return Page(shape: .singlePost, payload: wrap(post))
      case .userLookupID:
        guard
          let value = [author, reader, account, secondAccount].first(where: { $0.id == query.owner }
          )
        else {
          return nil
        }
        return Page(shape: .userProfile, payload: wrap(user(value)))
      case .user, .userName:
        guard
          query.child == nil
            || ["replies", "reposts", "media", "articles"].contains(query.child ?? "")
        else {
          return nil
        }
        // Like a live user timeline this carries only posts; the profile header comes from the
        // account's own entity data, seeded as the page's local detail.
        guard let owner = query.owner,
          let user = [author, reader, account, secondAccount].first(where: {
            query.timeline == .user
              ? $0.id == owner : $0.username.lowercased() == owner.lowercased()
          })
        else { return nil }
        // The local account has no posts in this dataset to seed its header from. Return
        // its explicit profile so an absent control is checked on a loaded page.
        if [account.id, secondAccount.id].contains(user.id), query.child == nil {
          return Page(shape: .userProfile, payload: wrap(Self.user(user)))
        }
        let entries: [JSONValue]
        switch query.child {
        case "media":
          entries =
            user.id == author.id
            ? [postEntry("800004", sort: 100), postEntry("800035", sort: 99)] : []
        case "replies":
          entries = user.id == reader.id ? [postEntry("800002", sort: 100)] : []
        case "articles":
          entries = user.id == author.id ? [postEntry("800062", sort: 100)] : []
        case "reposts":
          entries = user.id == reader.id && !emptyProfile ? Array(repostEntries.suffix(1)) : []
        default:
          entries =
            homeEntries.filter { $0.author == user.id }.map(\.entry)
            + (0..<extraPosts).filter { ($0 % 2 == 0 ? author.id : reader.id) == user.id }
            .map(generatedEntry)
        }
        var page = Page(shape: .urt, payload: urt(entries))
        page.header = wrap(Self.user(user))
        page.headerShape = .userProfile
        return page
      case .userDirectory:
        guard query.owner != nil,
          ["followers", "following", "verified", "known"].contains(query.child ?? "")
        else {
          return nil
        }
        let people =
          query.owner == secondAccount.id
          ? (query.child == "following" ? [author] : [])
          : (query.child == "following" ? [reader, author] : [author, reader])
        return Page(shape: .urt, payload: urt(userEntries(emptyProfile ? [] : people)))
      case .lists:
        return Page(
          shape: .urt, payload: urt(lists.enumerated().map { listEntry($1, sort: 100 - $0) }))
      case .listFollowers:
        guard query.child == nil, let list = query.owner,
          lists.contains(where: { $0.at(["id_str"])?.stringValue == list })
        else { return nil }
        return Page(
          shape: .scopedDirectory,
          payload: urt(userEntries(list == "700001" ? [reader, author] : [])))
      case .listSuggestions:
        guard query.child == nil, query.owner != nil else { return nil }
        return Page(shape: .scopedDirectory, payload: urt(userEntries([author])))
      case .listDiscovery:
        guard query.owner == query.account.userID else { return nil }
        return Page(
          shape: .scopedDirectory,
          payload: urt(discoveryLists.enumerated().map { listEntry($1, sort: 100 - $0) }))
      case .userLists:
        let shown: [JSONValue]
        switch (query.child, query.owner) {
        // The author is on its own public list; the reader is on both.
        case ("memberships"?, author.id?): shown = [lists[0]]
        case ("memberships"?, reader.id?): shown = lists
        case ("combined"?, author.id?): shown = [lists[0]]
        case ("memberships"?, _?), ("combined"?, _?): shown = []
        // Without the list server, the account's own list has no known members.
        case ("ownerships"?, let owner?) where owner != query.account.userID:
          shown = [lists[1]]
        default: return nil
        }
        return Page(
          shape: .scopedDirectory,
          payload: urt(shown.enumerated().map { listEntry($1, sort: 100 - $0) }))
      case .list:
        var page = Page(shape: .urt, payload: urt(homeEntries.map(\.entry)))
        if direction == .refresh {
          page.header = lists.first { $0.at(["id_str"])?.stringValue == query.owner }.map(wrap)
        }
        return page
      case .community:
        var page = Page(
          shape: .urt, payload: urt(homeEntries.map(\.entry) + (0..<extraPosts).map(generatedEntry))
        )
        if direction == .refresh {
          page.header = (communities + [approvalCommunity]).first {
            $0.at(["rest_id"])?.stringValue == query.owner
          }
          .map { .object(["synthetic": .object(["timeline": $0])]) }
          page.headerShape = .communityHeader
        }
        return page
      case .communityMedia:
        guard query.owner == "600001", query.child == nil else { return nil }
        return Page(shape: .scopedDirectory, payload: urt([postEntry("800004", sort: 100)]))
      case .communityMembers:
        guard query.owner == "600001", query.child == nil || query.child == "moderators" else {
          return nil
        }
        let people = query.child == nil ? [author, reader, account] : [author]
        return Page(
          shape: .communityMemberSlice,
          payload: wrap(
            .object([
              "items_results": .array(people.map { user($0) }), "slice_info": .object([:]),
            ])))
      case .communitySearch:
        guard query.owner == "600001", !query.filter.isEmpty else { return nil }
        // The welcome post answers any search, the way X returns matches it chose.
        return Page(shape: .scopedDirectory, payload: urt([postEntry("800001", sort: 100)]))
      case .communitiesFeed:
        guard query.owner == query.account.userID else { return nil }
        if query.sort == "trending" {
          // As observed: suggested communities in a module, rather than posts.
          return Page(
            shape: .scopedDirectory,
            payload: urt([
              .object([
                "entryId": .string("communities-suggested"), "sortIndex": .string("100"),
                "content": .object([
                  "__typename": .string("TimelineTimelineModule"),
                  "items": .array(
                    [communities[1], approvalCommunity].map { community in
                      .object([
                        "entryId": .string(
                          "community-" + (community.at(["rest_id"])?.stringValue ?? "")),
                        "item": .object([
                          "itemContent": .object([
                            "__typename": .string("TimelineCommunity"),
                            "community_results": .object(["result": community]),
                          ])
                        ]),
                      ])
                    }),
                ]),
              ])
            ]))
        }
        return Page(shape: .scopedDirectory, payload: urt(homeEntries.prefix(3).map(\.entry)))
      case .communitiesExplore:
        guard query.owner == query.account.userID else { return nil }
        return Page(
          shape: .scopedDirectory,
          payload: urt(
            query.child == "synthetic-technology"
              ? [postEntry("800002", sort: 100)] : homeEntries.prefix(2).map(\.entry)))
      case .communityDiscovery:
        guard query.owner == query.account.userID else { return nil }
        return Page(
          shape: .scopedDirectory,
          payload: urt(
            [communities[1], approvalCommunity].enumerated().map { index, community in
              .object([
                "entryId": .string("community-" + (community.at(["rest_id"])?.stringValue ?? "")),
                "sortIndex": .string(String(100 - index)),
                "content": .object([
                  "__typename": .string("TimelineTimelineItem"),
                  "itemContent": .object([
                    "__typename": .string("TimelineCommunity"),
                    "community_results": .object(["result": community]),
                  ]),
                ]),
              ])
            }))
      case .communityTopics:
        guard query.owner == query.account.userID else { return nil }
        return Page(
          shape: .communityTopics,
          payload: wrap(
            .array([
              .object([
                "topic_id": .string("synthetic-technology"), "topic_name": .string("Technology"),
              ]),
              .object(["topic_id": .string("synthetic-art"), "topic_name": .string("Art")]),
            ])))
      case .communities:
        return Page(
          shape: .communityMemberships,
          payload: wrap(
            .object(["items_results": .array(communities.map { .object(["result": $0]) })])))
      case .topic:
        guard topics.contains(where: { $0.at(["tag"])?.stringValue == query.owner }) else {
          return nil
        }
        return Page(shape: .urt, payload: urt(homeEntries.prefix(2).map(\.entry)))
      case .custom:
        guard let owner = query.owner, UUID(uuidString: owner) != nil else { return nil }
        return Page(shape: .discoveredURT, payload: urt(homeEntries.prefix(3).map(\.entry)))
      case .pinnable:
        return Page(
          shape: .pinnableTimelines,
          payload: wrap(.object(["pinnable_timelines": .array(pinnable)])))
      case .pinned:
        return Page(
          shape: .pinnedTimelines,
          payload: wrap(
            .object([
              "pinned_timelines": .array([
                .object(["__typename": .string("ListPinnedTimeline"), "list": lists[0]]),
                .object([
                  "__typename": .string("CommunityPinnedTimeline"),
                  "community_results": .object(["result": communities[0]]),
                ]),
              ])
            ])))
      case .userLookup, .userPosts, .listHeader, .listMembers, .communityHeader,
        .replyCapabilities, .hiddenReplies, .card, .notifications, .editHistory, .postInteractions:
        return nil
      }
    }
  }
#endif
