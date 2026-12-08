import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

extension ReviewedTimelineCatalog {
  func userPostsProfile(
    _ kind: UserPostsKind, query: QueryIdentity, browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    let id: EndpointID =
      switch kind {
      case .posts: .rweb006Web1
      case .replies: .rweb022Web1
      case .media(.photos): .rweb023Web1
      case .media(.videos): .rweb024Web1
      case .articles: .rweb041Web1
      case .reposts: .rweb075Web1
      }
    let record = registry.reviewed(id)
    let acceptsCursor = record?.requestVariables.contains("cursor") == true
    return try? Self.profile(record, browser: browser) { request in
      guard let user = request.query.owner, !user.isEmpty else {
        throw TimelineReadError.unconfigured
      }
      if kind == .articles {
        guard case .userPosts(_, _, .articles) = TimelineQuery(request.query) else {
          throw TimelineReadError.unconfigured
        }
      }
      switch request.direction {
      case .refresh: return ["userId": .string(user)]
      case .append:
        guard acceptsCursor, let cursor = request.cursor, !cursor.token.isEmpty else {
          throw TimelineReadError.unconfigured
        }
        if kind == .articles,
          cursor.context
            != UserProfileNormalizer.cursorContext(
              UserIdentity(userID: user), section: UserProfileSection.articles.rawValue)
        {
          throw NormalizationError.unexpectedIdentity
        }
        return ["userId": .string(user), "cursor": .string(cursor.token)]
      default: throw TimelineReadError.unconfigured
      }
    }
  }

  func userDirectoryProfile(
    userID: String, section: UserDirectorySection, query: QueryIdentity, browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    let id: EndpointID =
      switch section {
      case .followers: .rweb025Web1
      case .following: .rweb026Web1
      case .verified: .rweb076Web1
      case .known: .rweb077Web1
      }
    let record = registry.reviewed(id)
    let acceptsCursor = record?.requestVariables.contains("cursor") == true
    return try? Self.profile(record, browser: browser, shape: .userDirectory) { request in
      guard request.query == query else { throw TimelineReadError.unconfigured }
      var values: [String: JSONValue] = ["userId": .string(userID)]
      switch request.direction {
      case .refresh: break
      case .append:
        guard acceptsCursor, let cursor = request.cursor, !cursor.token.isEmpty,
          cursor.context
            == UserDirectoryNormalizer.cursorContext(user: userID, directory: section.rawValue)
        else { throw NormalizationError.unexpectedIdentity }
        values["cursor"] = .string(cursor.token)
      default: throw TimelineReadError.unconfigured
      }
      return values
    }
  }

  func ownLikesProfile(
    account: AccountID, userID: String, query: QueryIdentity, browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    guard userID == account.userID else { return nil }
    let record = registry.reviewed(.rweb040Web1)
    let acceptsCursor = record?.requestVariables.contains("cursor") == true
    return try? Self.profile(
      record, browser: browser, shape: .ownLikes, maximumRedirectHops: 0, maximumAttempts: 2
    ) { request in
      guard request.query == query else { throw TimelineReadError.unconfigured }
      var values: [String: JSONValue] = ["userId": .string(userID)]
      switch request.direction {
      case .refresh: break
      case .append:
        guard acceptsCursor, let cursor = request.cursor, !cursor.token.isEmpty,
          cursor.context == OwnLikesNormalizer.cursorContext(user: userID)
        else { throw TimelineReadError.unconfigured }
        values["cursor"] = .string(cursor.token)
      default: throw TimelineReadError.unconfigured
      }
      return values
    }
  }

  func relationshipDirectoryProfile(
    account: AccountID, owner: String, section: RelationshipDirectorySection,
    query: QueryIdentity, browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    guard owner == account.userID else { return nil }
    let id: EndpointID =
      switch section {
      case .blocked: .rweb036Web1
      case .muted: .rweb037Web1
      }
    return profile(id, browser: browser, shape: .relationshipDirectory) { request in
      // Only the observed first page and refresh are reviewed. A returned Bottom cursor
      // does not authorize an unobserved pagination request.
      guard request.query == query, request.direction == .refresh else {
        throw TimelineReadError.unconfigured
      }
      return [:]
    }
  }

  func postInteractionsProfile(
    postID: String, section: PostInteractionsSection, query: QueryIdentity,
    browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    guard postID.utf8.count <= 1024 else { return nil }
    let record: EndpointID =
      switch section {
      case .quotes: .xgql398Web2
      case .likes: .rweb045Web1
      case .reposts: .rweb044Web1
      }
    // A search operator is a wire grammar, not an integer identity. Reject separators and
    // operators instead of interpolating arbitrary route input into an authenticated query.
    if section == .quotes && !postID.utf8.allSatisfy({ (48...57).contains($0) }) { return nil }
    return try? Self.profile(
      registry.reviewed(record),
      browser: browser, shape: .postInteractions,
      maximumRedirectHops: 0, maximumAttempts: 2
    ) { request in
      guard request.query == query else { throw TimelineReadError.unconfigured }
      var values: [String: JSONValue] =
        section == .quotes
        ? ["rawQuery": .string("quoted_tweet_id:" + postID)] : ["tweetId": .string(postID)]
      switch request.direction {
      case .refresh:
        guard request.cursor == nil else { throw TimelineReadError.unconfigured }
      case .append where section == .reposts:
        guard let cursor = request.cursor, !cursor.token.isEmpty,
          cursor.context
            == PostInteractionNormalizer.cursorContext(
              account: query.account, post: postID,
              directory: PostInteractionsSection.reposts.rawValue
            )
        else { throw NormalizationError.unexpectedIdentity }
        values["cursor"] = .string(cursor.token)
      default: throw TimelineReadError.unconfigured
      }
      return values
    }
  }

  func editHistoryProfile(postID: String, query: QueryIdentity, browser: BrowserProfile)
    -> TimelineRequestProfile?
  {
    guard postID.utf8.count <= 1024 else { return nil }
    return try? Self.profile(
      registry.reviewed(.rweb043Web1), browser: browser, shape: .editHistory,
      maximumRedirectHops: 0, maximumAttempts: 2
    ) { request in
      guard request.query == query, request.direction == .refresh, request.cursor == nil else {
        throw TimelineReadError.unconfigured
      }
      return ["tweetId": .string(postID)]
    }
  }

  func hiddenRepliesProfile(postID: String, query: QueryIdentity, browser: BrowserProfile)
    -> TimelineRequestProfile?
  {
    profile(.xgql373Web1, browser: browser, shape: .hiddenReplies) { request in
      guard request.query == query, request.direction == .refresh else {
        throw TimelineReadError.unconfigured
      }
      return ["rootTweetId": .string(postID)]
    }
  }

  func postDetailProfile(
    id: PostIdentity, sort: ReplySort, query: QueryIdentity, browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    if sort == .relevance {
      // Legacy detail/cache identity and management confirmation keep the original record.
      return profile(.xgql440Web1, browser: browser) {
        Self.cursorValues($0).merging(["focalTweetId": .string(id.postID)]) { $1 }
      }
    }
    return try? Self.profile(
      registry.reviewed(.xgql440Web2), browser: browser,
      maximumRedirectHops: 0, maximumAttempts: 2
    ) { request in
      guard request.query == query else { throw TimelineReadError.unconfigured }
      var values: [String: JSONValue] = [
        "focalTweetId": .string(id.postID), "rankingMode": .string(sort.rankingMode),
      ]
      switch request.direction {
      case .refresh: break
      case .append:
        guard let next = request.cursor, !next.token.isEmpty else {
          throw TimelineReadError.unconfigured
        }
        values["cursor"] = .string(next.token)
      default: throw TimelineReadError.unconfigured
      }
      return values
    }
  }
}
