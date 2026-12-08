#if DEBUG
  public import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import RoostProtocol
  import Synchronization

  /// unreposted start, its counts.
  public nonisolated final class SyntheticWrites: Sendable {
    /// Likes, reposts and bookmarks X holds; kept across launches of one UI-test root, so a
    /// restarted app reads back what X applied before it ended.
    private let state: Mutex<[AccountID: [String: [PostAction: Bool]]]>
    private let stateFile: URL?
    private let deleted = Mutex<Set<String>>([])
    private let followed = Mutex<[AccountID: [String: Bool]]>([:])
    private let userActions = Mutex<[AccountID: [String: [String: Bool]]]>([:])
    private let profileFields: Mutex<[AccountID: OwnProfileFields]>
    private let profileFile: URL?
    /// The pinned lists and communities in order, once a synthetic pin changed them.
    private let pinned: Mutex<[AccountID: [PinnedTimelineTarget]]>
    private let pinnedFile: URL?
    /// Lists followed or unfollowed here.
    private let followedLists = Mutex<[AccountID: [String: Bool]]>([:])
    /// Communities joined or left here.
    private let memberships = Mutex<[AccountID: [String: Bool]]>([:])
    private let votes = Mutex<[AccountID: [String: PollChoiceID]]>([:])
    private let choiceImagePosts: Mutex<[AccountID: JSONValue]>
    private let choiceImageFile: URL?

    func createChoiceImagePost(text: String, card: CreatedPollCard, owner: AccountRef)
      -> PostIdentity
    {
      let identity = PostIdentity(postID: "810099001")
      let post = SyntheticTimelines.createdPollPost(
        identity.postID, text: text, card: card, owner: owner)
      choiceImagePosts.withLock {
        $0[owner.id] = post
        Self.save($0, to: choiceImageFile)
      }
      return identity
    }

    func choiceImagePage(for query: QueryIdentity) -> SyntheticTimelines.Page? {
      guard query.timeline == .post, query.owner == "810099001",
        let post = choiceImagePosts.withLock({ $0[query.account] })
      else { return nil }
      return SyntheticTimelines.Page(
        shape: .singlePost,
        payload: .object(["synthetic": .object(["timeline": .object(["result": post])])]))
    }
    /// Only synthetic server approval requests persist; each UI-test root isolates its state.
    private let approvalRequests: Mutex<[String: [String]]>
    private let approvalFile: URL?

    public init(directory: URL? = nil) {
      let stateFile = directory?.appendingPathComponent("post-interactions-v1.json")
      self.stateFile = stateFile
      state = Mutex(
        Self.load([AccountID: [String: [PostAction: Bool]]].self, from: stateFile) ?? [:])
      let profileFile = directory?.appendingPathComponent("profile-v1.json")
      self.profileFile = profileFile
      profileFields = Mutex(Self.load([AccountID: OwnProfileFields].self, from: profileFile) ?? [:])
      let pinnedFile = directory?.appendingPathComponent("pinned-v1.json")
      self.pinnedFile = pinnedFile
      pinned = Mutex(Self.load([AccountID: [PinnedTimelineTarget]].self, from: pinnedFile) ?? [:])
      let choiceImageFile = directory?.appendingPathComponent("choice-image-posts-v1.json")
      self.choiceImageFile = choiceImageFile
      choiceImagePosts = Mutex(
        Self.load([AccountID: JSONValue].self, from: choiceImageFile) ?? [:])
      let approvalFile = directory?.appendingPathComponent("community-requests-v1.json")
      self.approvalFile = approvalFile
      approvalRequests = Mutex(Self.load([String: [String]].self, from: approvalFile) ?? [:])
    }

    private static func load<T: Decodable>(_ type: T.Type, from file: URL?) -> T? {
      guard let file, let data = try? Data(contentsOf: file) else { return nil }
      return try? JSONDecoder().decode(type, from: data)
    }

    private static func save<T: Encodable>(_ value: T, to file: URL?) {
      guard let file, let data = try? JSONEncoder().encode(value) else { return }
      let directory = file.deletingLastPathComponent()
      try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try? data.write(to: file, options: .atomic)
    }

    func requestCommunity(_ community: String, account: AccountID) throws {
      try approvalRequests.withLock { current in
        let accountKey = account.storageKey
        guard !(current[accountKey] ?? []).contains(community) else {
          throw PublishingError.rejected
        }
        current[accountKey, default: []].append(community)
        Self.save(current, to: approvalFile)
      }
    }

    func vote(_ choice: PollChoiceID, post: PostIdentity, account: AccountID) {
      votes.withLock { $0[account, default: [:]][post.postID] = choice }
    }

    func profile(account: AccountID) -> OwnProfileFields? {
      profileFields.withLock { $0[account] }
    }
    func changeProfile(_ fields: OwnProfileFields, account: AccountID) {
      profileFields.withLock {
        $0[account] = fields
        Self.save($0, to: profileFile)
      }
    }

    func record(_ action: PostAction, _ value: Bool, post: PostIdentity, account: AccountID) {
      state.withLock {
        $0[account, default: [:]][post.postID, default: [:]][action] = value
        Self.save($0, to: stateFile)
      }
    }

    func pin(_ target: PinnedTimelineTarget, account: AccountID) {
      pinned.withLock { current in
        var set = current[account] ?? [.list("700001"), .community("600001")]
        if !set.contains(target) { set.append(target) }
        current[account] = set
        savePinned(current)
      }
    }

    func setPinned(_ targets: [PinnedTimelineTarget], account: AccountID) {
      pinned.withLock {
        $0[account] = targets
        savePinned($0)
      }
    }

    private func savePinned(_ value: [AccountID: [PinnedTimelineTarget]]) {
      Self.save(value, to: pinnedFile)
    }

    func joinCommunity(_ value: Bool, community: String, account: AccountID) {
      memberships.withLock { $0[account, default: [:]][community] = value }
    }

    /// Unfollowing a list also unpins it, as X does.
    func followList(_ value: Bool, list: String, account: AccountID) {
      followedLists.withLock { $0[account, default: [:]][list] = value }
      guard !value else { return }
      pinned.withLock { current in
        current[account] = (current[account] ?? [.list("700001"), .community("600001")]).filter {
          $0 != .list(list)
        }
        savePinned(current)
      }
    }

    func follow(_ value: Bool, user: UserIdentity, account: AccountID) {
      followed.withLock { $0[account, default: [:]][user.userID] = value }
    }
    func following(_ user: UserIdentity, owner: AccountRef, initial: Bool) -> Bool {
      let value = apply(
        to: .object([
          "__typename": .string("User"), "rest_id": .string(user.userID),
          "relationship_perspectives": .object(["following": .bool(initial)]),
        ]), account: owner.id)
      return value.at(["relationship_perspectives", "following"])?.boolValue ?? initial
    }

    func changeUser(_ action: UserAction, user: UserIdentity, account: AccountID) {
      userActions.withLock { values in
        values[account, default: [:]][user.userID, default: [:]][
          action.field == .muted ? "muting" : "blocking"] = action.desired
        if action == .block {
          values[account, default: [:]][user.userID, default: [:]]["following"] = false
          values[account, default: [:]][user.userID, default: [:]]["followed_by"] = false
        }
      }
    }

    /// A deleted post reads back as X's tombstone.
    func delete(_ post: PostIdentity) { _ = deleted.withLock { $0.insert(post.postID) } }

    func apply(to payload: JSONValue, account: AccountID, preservingDeletedBodies: Set<String> = [])
      -> JSONValue
    {
      let changes = state.withLock { $0[account] ?? [:] }
      let deleted = deleted.withLock { $0 }.subtracting(preservingDeletedBodies)
      let followed = followed.withLock { $0[account] ?? [:] }
      let userActions = userActions.withLock { $0[account] ?? [:] }
      let profile = profile(account: account)
      let pinned = pinned.withLock { $0[account] }
      let followedLists = followedLists.withLock { $0[account] ?? [:] }
      let memberships = memberships.withLock { $0[account] ?? [:] }
      let votes = votes.withLock { $0[account] ?? [:] }
      let approvalRequests = approvalRequests.withLock { Set($0[account.storageKey] ?? []) }
      guard
        !changes.isEmpty || !deleted.isEmpty || !followed.isEmpty || !userActions.isEmpty
          || pinned != nil || profile != nil
          || !followedLists.isEmpty || !memberships.isEmpty || !votes.isEmpty
          || !approvalRequests.isEmpty
      else {
        return payload
      }
      func walk(_ value: JSONValue) -> JSONValue {
        switch value {
        case .array(let items): return .array(items.map(walk))
        case .object(var object):
          for (key, item) in object { object[key] = walk(item) }
          if let profile, object["__typename"] == .string("User"),
            object["rest_id"] == .string(account.userID)
          {
            var core = object["core"]?.objectValue ?? [:]
            core["name"] = .string(profile.name)
            object["core"] = .object(core)
            object["profile_bio"] = .object(["description": .string(profile.bio)])
            object["location"] = .object(["location": .string(profile.location)])
            object["website"] = .object(["url": .string(profile.website)])
          }
          // The pinned set shows the pinned lists and communities in order.
          if let pinned, object["pinned_timelines"]?.arrayValue != nil {
            object["pinned_timelines"] = .array(
              pinned.compactMap { target in
                switch target {
                case .list(let id):
                  SyntheticTimelines.lists.first { $0.at(["id_str"]) == .string(id) }.map {
                    JSONValue.object(["__typename": .string("ListPinnedTimeline"), "list": $0])
                  }
                case .tag(let id):
                  SyntheticTimelines.topics.first { $0.at(["tag"]) == .string(id) }
                case .community(let id):
                  SyntheticTimelines.communities.first { $0.at(["rest_id"]) == .string(id) }.map {
                    JSONValue.object([
                      "__typename": .string("CommunityPinnedTimeline"),
                      "community_results": .object(["result": $0]),
                    ])
                  }
                }
              })
            return .object(object)
          }
          if object["member_count"] != nil, let id = object["id_str"]?.stringValue,
            let following = followedLists[id]
          {
            object["following"] = .bool(following)
          }
          if object["role"] != nil, let id = object["rest_id"]?.stringValue,
            let member = memberships[id]
          {
            object["role"] = .string(member ? "Member" : "NonMember")
          }
          if object["role"] != nil, let id = object["rest_id"]?.stringValue,
            approvalRequests.contains(id)
          {
            object["role"] = .string("NonMember")
            var actions = object["actions"]?.objectValue ?? [:]
            actions["join_action_result"] = .object([
              "__typename": .string("CommunityJoinActionUnavailable"),
              "reason": .string("ViewerRequestPending"),
            ])
            object["actions"] = .object(actions)
          }
          if object["__typename"] == .string("User"), let id = object["rest_id"]?.stringValue,
            let following = followed[id]
          {
            var fields = object["relationship_perspectives"]?.objectValue ?? [:]
            fields["following"] = .bool(following)
            object["relationship_perspectives"] = .object(fields)
            if var counts = object["relationship_counts"]?.objectValue,
              let followers = counts["followers"]?.integerValue
            {
              counts["followers"] = .integer(followers + (following ? 1 : 0))
              object["relationship_counts"] = .object(counts)
            }
          }
          if object["__typename"] == .string("User"), let id = object["rest_id"]?.stringValue,
            let changes = userActions[id]
          {
            var fields = object["relationship_perspectives"]?.objectValue ?? [:]
            for (key, value) in changes { fields[key] = .bool(value) }
            object["relationship_perspectives"] = .object(fields)
          }
          if object["__typename"] == .string("Tweet"), let id = object["rest_id"]?.stringValue,
            deleted.contains(id)
          {
            return .object([
              "__typename": .string("TweetTombstone"), "rest_id": .string(id),
              "tombstone": .object(["text": .object(["text": .string("This post was deleted.")])]),
            ])
          }
          if object["__typename"] == .string("Tweet"), let id = object["rest_id"]?.stringValue,
            let choice = votes[id], var card = object["card"]?.objectValue,
            var legacy = card["legacy"]?.objectValue,
            var bindings = legacy["binding_values"]?.arrayValue
          {
            bindings.removeAll {
              $0.at(["key"]) == .string("selected_choice")
                || ($0.at(["key"])?.stringValue?.hasSuffix("_count") == true
                  && $0.at(["key"]) != .string("choice_count"))
            }
            func binding(_ key: String, _ value: String) -> JSONValue {
              .object([
                "key": .string(key),
                "value": .object([
                  "type": .string("STRING"), "string_value": .string(value),
                ]),
              ])
            }
            bindings.append(binding("selected_choice", String(choice.rawValue.dropFirst(6))))
            for index in 1...4
            where bindings.contains(where: {
              $0.at(["key"]) == .string("choice\(index)_label")
            }) {
              bindings.append(
                binding("choice\(index)_count", choice.rawValue == "choice\(index)" ? "1" : "0"))
            }
            legacy["binding_values"] = .array(bindings)
            card["legacy"] = .object(legacy)
            object["card"] = .object(card)
          }
          guard object["__typename"] == .string("Tweet"),
            let id = object["rest_id"]?.stringValue, let change = changes[id]
          else { return .object(object) }
          var perspective = object["perspective"]?.objectValue ?? [:]
          var counts = object["counts"]?.objectValue ?? [:]
          for (action, on) in change {
            let (flag, count): (String, String?) =
              switch action {
              case .like: ("favorited", "favorite_count")
              case .repost: ("retweeted", "retweet_count")
              case .bookmark: ("bookmarked", nil)
              }
            let wasOn = perspective[flag] == .bool(true)
            perspective[flag] = .bool(on)
            if let count, wasOn != on, let current = counts[count]?.integerValue {
              counts[count] = .integer(max(0, current + (on ? 1 : -1)))
            }
          }
          object["perspective"] = .object(perspective)
          object["counts"] = .object(counts)
          return .object(object)
        default: return value
        }
      }
      return walk(payload)
    }
  }

#endif
