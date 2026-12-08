import Foundation
public import RoostDomain
public import RoostIdentity

extension ThreadPostDetail {
  public static func decode(_ data: JSONValue, timelinePath: [String], post: PostIdentity) throws
    -> Self
  {
    guard let instructions = data.at(timelinePath + ["instructions"])?.arrayValue,
      instructions.count <= 10_000
    else { throw ThreadDetailError.unconfirmed }
    var candidates: [JSONValue] = []
    var ordinary = true
    var wrappedFocal = false
    var warningFocal: PostMediaWarning?
    var restrictedFocal = false
    func item(_ value: JSONValue) {
      guard let result = value.at(["itemContent", "tweet_results", "result"]) else { return }
      let type = result.at(["__typename"])?.stringValue
      let wrapped = type == "TweetWithVisibilityResults"
      let tweet = wrapped ? result.at(["tweet"]) : result
      // A visibility-wrapped tweet omits its own __typename; the wrapper identifies it as a
      // Tweet. It can confirm identity and content, but management stays closed because the
      // stricter ordinary path was not observed for it.
      if let tweet,
        tweet.at(["__typename"])?.stringValue == "Tweet" || wrapped,
        tweet.at(["rest_id"])?.stringValue == post.postID
      {
        if candidates.isEmpty { wrappedFocal = wrapped }
        if wrapped {
          let onlyMediaVisibility = PostMediaWarning.onlyMediaVisibility(result)
          let decoded = PostMediaWarning.decode(result.at(["mediaVisibilityResults"]))
          if !onlyMediaVisibility || decoded == nil {
            restrictedFocal = true
          } else if warningFocal == nil {
            warningFocal = decoded
          }
        }
        candidates.append(tweet)
        ordinary = ordinary && type == "Tweet"
      }
    }
    var entries = 0
    for instruction in instructions {
      var rows = instruction.at(["entries"])?.arrayValue ?? []
      if let entry = instruction.at(["entry"]) { rows.append(entry) }
      for row in rows {
        entries += 1
        guard entries <= 10_000 else { throw ThreadDetailError.unconfirmed }
        guard let content = row.at(["content"]) else { continue }
        item(content)
        for child in content.at(["items"])?.arrayValue ?? [] {
          entries += 1
          guard entries <= 10_000 else { throw ThreadDetailError.unconfirmed }
          if let value = child.at(["item"]) { item(value) }
        }
      }
    }
    guard let tweet = candidates.first, candidates.allSatisfy({ $0 == tweet }),
      let legacy = tweet.at(["legacy"]), legacy.objectValue != nil,
      let author = tweet.at(["core", "user_results", "result", "rest_id"])?.stringValue,
      !author.isEmpty, legacy.at(["user_id_str"])?.stringValue == author,
      legacy.at(["id_str"])?.stringValue == post.postID,
      let conversation = legacy.at(["conversation_id_str"])?.stringValue, !conversation.isEmpty,
      let textValue = WirePaths.postText.compactMap({ tweet.at($0) }).first,
      let text = textValue.stringValue
    else { throw ThreadDetailError.unconfirmed }
    func optionalID(_ key: String) throws -> String? {
      guard let raw = legacy.at([key]), raw != .null else { return nil }
      guard let id = raw.stringValue, !id.isEmpty else { throw ThreadDetailError.unconfirmed }
      return id
    }
    let parent = try optionalID("in_reply_to_status_id_str")
    let replyAuthor = try optionalID("in_reply_to_user_id_str")
    guard (parent == nil) == (replyAuthor == nil) else { throw ThreadDetailError.unconfirmed }
    let media =
      legacy.at(["extended_entities", "media"])?.arrayValue
      ?? legacy.at(["entities", "media"])?.arrayValue ?? []
    let mediaIDs = media.compactMap { $0.at(["id_str"])?.stringValue }
    guard mediaIDs.count == media.count, mediaIDs.allSatisfy({ !$0.isEmpty }),
      Set(mediaIDs).count == mediaIDs.count
    else { throw ThreadDetailError.unconfirmed }
    let evidence = media.compactMap { value -> PostMediaEvidence? in
      guard let id = value.at(["id_str"])?.stringValue,
        let type = value.at(["type"])?.stringValue,
        let kind = PostMediaEvidence.Kind(rawValue: type)
      else { return nil }
      let raw = value.at(["ext_alt_text"])
      guard raw == nil || raw == .null || raw?.stringValue != nil else { return nil }
      let tags = NormalizationState.taggedUsers(value)?.map {
        PostMediaTag(userID: $0.user.userID, username: $0.username)
      }
      let source = NormalizationState.sourceVideo(value).map {
        PostMediaEvidence.VideoSource(postID: $0.post.postID, authorID: $0.author.userID)
      }
      return PostMediaEvidence(
        id: id, kind: kind, altText: raw?.stringValue, taggedPeople: tags, videoSource: source)
    }
    let authorProtected = tweet.at(["core", "user_results", "result", "privacy", "protected"])?
      .boolValue
    var result = Self(
      post: post, author: UserIdentity(userID: author), authorProtected: authorProtected,
      parent: parent.map { PostIdentity(postID: $0) },
      replyAuthor: replyAuthor.map { UserIdentity(userID: $0) },
      conversation: PostIdentity(postID: conversation), text: text,
      quoteEvidence: quoteEvidence(tweet, legacy: legacy),
      communityID: tweet.at(["community_results", "result", "__typename"]) == .string("Community")
        ? tweet.at(["community_results", "result", "id_str"])?.stringValue : nil,
      mediaIDs: mediaIDs,
      mediaEvidence: evidence.count == media.count ? evidence : nil,
      replyControl: ReplyControl.decode(tweet, allowingVisibilityWrapper: wrappedFocal),
      disclosure: ContentDisclosure.decodeTweet(tweet),
      mediaWarning: restrictedFocal ? nil : warningFocal,
      managementAvailable: ordinary,
      restoredText: restoringText(text, legacy: legacy))
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "EEE MMM dd HH:mm:ss Z yyyy"
    result.createdAt = legacy.at(["created_at"])?.stringValue.flatMap { formatter.date(from: $0) }
    result.conversationMuted = ConversationMuteField.value(tweet)
    return result
  }

  private static func quoteEvidence(_ tweet: JSONValue, legacy: JSONValue)
    -> FieldInput<PostIdentity>
  {
    let declared: PostIdentity?
    if let raw = legacy.at(["quoted_status_id_str"]), raw != .null {
      guard let id = raw.stringValue, !id.isEmpty else { return .missing }
      declared = PostIdentity(postID: id)
    } else {
      declared = nil
    }
    let nested = NormalizationState.quotePaths.compactMap { tweet.at($0) }.filter { $0 != .null }
    switch legacy.at(["is_quote_status"]) {
    case .bool(false):
      guard declared == nil, nested.isEmpty else { return .missing }
      return .null
    case .bool(true):
      guard let declared else { return .missing }
      for value in nested {
        if value.objectValue?.isEmpty == true { continue }
        let result = value.at(["result"]) ?? value
        if result == .null || result.objectValue?.isEmpty == true { continue }
        let type = result.at(["__typename"])?.stringValue
        let body = type == "TweetWithVisibilityResults" ? result.at(["tweet"]) : result
        if let id = body?.at(["rest_id"])?.stringValue, !id.isEmpty {
          guard body?.at(["__typename"]) == .string("Tweet"),
            PostIdentity(postID: id) == declared,
            body?.at(["legacy", "id_str"]).map({ $0 == .string(id) }) ?? true
          else { return .missing }
        } else {
          guard type == "TweetUnavailable" || type == "TweetTombstone" else { return .missing }
        }
      }
      return .value(declared)
    default: return .missing
    }
  }

  private static func restoringText(_ text: String, legacy: JSONValue) -> String? {
    let scalars = Array(text.unicodeScalars)
    var edits: [(Int, Int, String)] = []
    for (kind, replacements) in [
      ("urls", legacy.at(["entities", "urls"])?.arrayValue ?? []),
      ("media", legacy.at(["entities", "media"])?.arrayValue ?? []),
    ] {
      for entity in replacements {
        guard let indices = entity.at(["indices"])?.arrayValue, indices.count == 2,
          let start = indices[0].integerValue.flatMap(Int.init(exactly:)),
          let end = indices[1].integerValue.flatMap(Int.init(exactly:)),
          start >= 0, end > start, end <= scalars.count,
          let raw = entity.at(["url"])?.stringValue,
          String(String.UnicodeScalarView(scalars[start..<end])) == raw
        else { return nil }
        let replacement: String
        if kind == "media" {
          replacement = ""
        } else if let expanded = entity.at(["expanded_url"])?.stringValue {
          replacement = expanded
        } else {
          return nil
        }
        if !edits.contains(where: { $0.0 == start && $0.1 == end && $0.2 == replacement }) {
          edits.append((start, end, replacement))
        }
      }
    }
    edits.sort { $0.0 < $1.0 }
    var cursor = 0
    var result = ""
    for (start, end, replacement) in edits {
      guard start >= cursor else { return nil }
      result += String(String.UnicodeScalarView(scalars[cursor..<start])) + replacement
      cursor = end
    }
    return result + String(String.UnicodeScalarView(scalars[cursor...]))
  }
}
