import Foundation
import RoostDomain
import RoostIdentity
import RoostLinks
import RoostText

extension NormalizationState {
  // The leaf fragment uses a different client alias for the same quoted_status_result field.
  // Keep response compatibility separate from endpoint IDs and enabled request profiles.
  static let quotePaths = WirePaths.postQuote + [["nestedQuotedPostResults"]]

  /// Normalizes a user object into a shared `UserPatch` plus an account-scoped `RelationshipPatch`
  /// so viewer relationship perspectives stay partitioned by viewing account.
  mutating func user(_ wrapper: JSONValue) -> UserIdentity? {
    let value = wrapper.at(["result"]) ?? wrapper
    guard value.objectValue != nil else {
      issue(.invalidItem, ["user_results"])
      return nil
    }
    let fallback = wrapper.at(["rest_id"])?.stringValue
    guard let rawID = identifier(value, fallback: fallback) else {
      issue(.missingIdentity, ["user_results", "rest_id"])
      return nil
    }
    let id = UserIdentity(userID: rawID)
    var patch = UserPatch(id: id, fetchedAt: context.fetchedAt)
    switch type(value) {
    case "UserUnavailable":
      patch.visibility = .value(.unavailable(value.at(["reason"])?.stringValue))
    case "User", nil: patch.visibility = .value(.visible)
    default: patch.visibility = .value(.unknown(type(value) ?? "unknown"))
    }
    let name = pick(value, WirePaths.userName)
    patch.name = string(name, path: ["core", "name"])
    let username = pick(
      value, WirePaths.userHandle)
    patch.username = string(username, path: ["core", "screen_name"])
    let avatar = pick(
      value,
      WirePaths.userAvatar)
    patch.avatarURL = field(avatar, path: ["avatar", "image_url"]) {
      SafeTextURL.parse($0.stringValue)
    }
    let bio = pick(
      value, WirePaths.userBio)
    patch.bio = string(bio, path: ["profile_bio", "description"])
    let banner = pick(value, [["banner", "image_url"], ["legacy", "profile_banner_url"]])
    patch.bannerURL = field(banner == .string("") ? .null : banner, path: ["banner", "image_url"]) {
      SafeTextURL.parse($0.stringValue)
    }
    patch.location = string(
      pick(value, [["location", "location"], ["legacy", "location"]]), path: ["location"])
    let website = pick(value, [["website", "url"], ["legacy", "url"]])
    patch.website = field(website == .string("") ? .null : website, path: ["website", "url"]) {
      guard let original = SafeTextURL.parse($0.stringValue) else { return nil }
      // The reviewed user shape carries website entities under profile_bio. Match the
      // exact supplied link; a bio link or another entity must never replace this website.
      let links = value.at(["profile_bio", "entities", "url", "urls"])?.arrayValue ?? []
      let matching = links.filter { $0.at(["url"])?.stringValue == website?.stringValue }
      guard matching.count == 1,
        let expanded = SafeTextURL.parse(matching[0].at(["expanded_url"])?.stringValue)
      else { return original }
      return expanded
    }
    let joined = pick(
      value, [["core", "created_at_ms"], ["core", "created_at"], ["legacy", "created_at"]])
    let formatter = dateParser
    patch.joinedAt = field(joined, path: ["core", "created_at"]) {
      if let milliseconds = $0.integerValue {
        guard (0...253_402_300_799_999).contains(milliseconds) else { return nil }
        return Date(timeIntervalSince1970: Double(milliseconds) / 1000)
      }
      return $0.stringValue.flatMap { formatter.date(from: $0) }
    }
    patch.protected = boolean(
      pick(value, [["privacy", "protected"], ["legacy", "protected"]]),
      path: ["privacy", "protected"])
    let verifiedFlags = [
      value.at(["is_blue_verified"])?.boolValue,
      value.at(["verification", "verified"])?.boolValue,
      value.at(["legacy", "verified"])?.boolValue,
    ].compactMap(\.self)
    if !verifiedFlags.isEmpty {
      patch.verified = .value(verifiedFlags.contains(true))
    }
    let followers = pick(
      value,
      [["relationship_counts", "followers"], ["legacy", "followers_count"], ["followers_count"]])
    patch.followers = count(followers, path: ["relationship_counts", "followers"])
    let following = pick(
      value,
      [["relationship_counts", "following"], ["legacy", "friends_count"], ["friends_count"]])
    patch.following = count(following, path: ["relationship_counts", "following"])
    let posts = pick(
      value, [["tweet_counts", "tweets"], ["legacy", "statuses_count"], ["statuses_count"]])
    patch.posts = count(posts, path: ["tweet_counts", "tweets"])
    if let rawWork = pick(
      value,
      [
        ["work_experience"], ["professional", "work_experience"], ["legacy", "work_experience"],
      ])
    {
      patch.workExperience = Self.workExperience(rawWork)
    }
    entities.users.append(patch)
    let relationships: [(RelationshipField, String)] = [
      (.following, "following"), (.followedBy, "followed_by"), (.muted, "muting"),
      (.blocked, "blocking"), (.blockedBy, "blocked_by"),
    ]
    var fields: [RelationshipField: FieldInput<Bool>] = [:]
    for (kind, key) in relationships {
      let raw = pick(value, [["relationship_perspectives", key], ["legacy", key], [key]])
      fields[kind] = boolean(raw, path: ["relationship_perspectives", key])
    }
    fields[.wantsReposts] = boolean(
      value.at(["legacy", "want_retweets"]), path: ["legacy", "want_retweets"])
    entities.relationships.append(
      RelationshipPatch(
        account: context.query.account, user: id, fetchedAt: context.fetchedAt, fields: fields))
    return id
  }

  private static func workExperience(_ raw: JSONValue) -> FieldInput<[UserWorkExperience]> {
    if raw == .null { return .null }
    let items: [JSONValue]
    if let direct = raw.arrayValue {
      items = direct
    } else if let wrapped = raw.at(["items"])?.arrayValue {
      items = wrapped
    } else {
      return .missing
    }
    func cleaned(_ value: JSONValue?) -> String? {
      guard let text = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
        !text.isEmpty
      else { return nil }
      return String(text.prefix(160))
    }
    func boundedInt(_ value: JSONValue?, range: ClosedRange<Int>) -> Int? {
      guard let number = value?.integerValue, number >= Int64(range.lowerBound),
        number <= Int64(range.upperBound)
      else { return nil }
      return Int(number)
    }
    var entries: [UserWorkExperience] = []
    entries.reserveCapacity(min(items.count, 12))
    for item in items.prefix(12) {
      let company =
        cleaned(item.at(["company_name"])) ?? cleaned(item.at(["companyName"]))
        ?? cleaned(item.at(["organization"])) ?? cleaned(item.at(["company", "name"]))
      guard let company else { continue }
      let role =
        cleaned(item.at(["title"])) ?? cleaned(item.at(["role"]))
        ?? cleaned(item.at(["position"]))
      let companyHandle =
        cleaned(item.at(["company_username"])) ?? cleaned(item.at(["companyUsername"]))
        ?? cleaned(item.at(["company_screen_name"]))
        ?? cleaned(item.at(["company", "screen_name"]))
      let startYear =
        boundedInt(item.at(["start_year"]), range: 1900...2200)
        ?? boundedInt(item.at(["startYear"]), range: 1900...2200)
        ?? boundedInt(item.at(["start_date", "year"]), range: 1900...2200)
      let startMonth =
        boundedInt(item.at(["start_month"]), range: 1...12)
        ?? boundedInt(item.at(["startMonth"]), range: 1...12)
        ?? boundedInt(item.at(["start_date", "month"]), range: 1...12)
      let endYear =
        boundedInt(item.at(["end_year"]), range: 1900...2200)
        ?? boundedInt(item.at(["endYear"]), range: 1900...2200)
        ?? boundedInt(item.at(["end_date", "year"]), range: 1900...2200)
      let endMonth =
        boundedInt(item.at(["end_month"]), range: 1...12)
        ?? boundedInt(item.at(["endMonth"]), range: 1...12)
        ?? boundedInt(item.at(["end_date", "month"]), range: 1...12)
      entries.append(
        UserWorkExperience(
          companyName: company, title: role, companyUsername: companyHandle,
          startYear: startYear, startMonth: startMonth, endYear: endYear, endMonth: endMonth))
    }
    return .value(entries)
  }

  /// X's translation of the post, when the response says one is available. Unavailable reads
  /// as null, so an earlier translation of the same post is not kept past it.
  mutating func translation(_ raw: JSONValue?) -> FieldInput<PostTranslation> {
    guard let raw, raw != .null else { return .missing }
    switch raw.at(["is_available"])?.boolValue {
    case false?: return .null
    case true?:
      guard let text = raw.at(["data", "translation"])?.stringValue, !text.isEmpty else {
        issue(.invalidItem, ["grok_translated_post_with_availability", "data", "translation"])
        return .missing
      }
      return .value(
        PostTranslation(
          text: text, sourceLanguage: raw.at(["data", "source_language"])?.stringValue,
          destinationLanguage: raw.at(["data", "destination_language"])?.stringValue))
    case nil:
      issue(.invalidItem, ["grok_translated_post_with_availability", "is_available"])
      return .missing
    }
  }

  mutating func editHistory(_ value: JSONValue, post: PostIdentity) -> FieldInput<PostEditHistory> {
    guard let control = value.at(["edit_control"]) else { return .missing }
    let initial = control.at(["edit_control_initial"]) ?? control
    guard let raw = initial.at(["edit_tweet_ids"])?.arrayValue, (1...128).contains(raw.count) else {
      issue(.invalidItem, ["edit_control", "edit_tweet_ids"])
      return .missing
    }
    let ids = raw.compactMap(\.stringValue).map { PostIdentity(postID: $0) }
    guard ids.count == raw.count, Set(ids).count == ids.count, ids.contains(post),
      ids.allSatisfy({ !$0.postID.isEmpty && $0.postID.utf8.count <= 1024 })
    else {
      issue(.invalidItem, ["edit_control", "edit_tweet_ids"])
      return .missing
    }
    if ids.count == 1 { return .null }
    guard let history = PostEditHistory(versions: ids, containing: post) else { return .missing }
    return .value(history)
  }

  /// Recursively normalizes a post and its nested quote/repost targets within `maximumDepth` and a
  /// per-branch `visited` set, without mutating input JSON to break cycles. Preserves outer repost
  /// events separately from inner posts, binds Note Tweet text and entities to their own revision,
  /// and keeps unavailable/tombstone wrappers as explicit business states.
  mutating func post(_ wrapper: JSONValue, depth: Int = 0, visited: Set<PostIdentity> = []) throws
    -> PostReference
  {
    try Task.checkCancellation()
    let value = wrapper.at(["result"]) ?? wrapper
    let rawID = identifier(value, fallback: wrapper.at(["rest_id"])?.stringValue)
    let id = rawID.map { PostIdentity(postID: $0) }
    guard depth < profile.maximumDepth else {
      issue(.budgetExceeded, ["post"])
      return .limited(id, reason: .depth)
    }
    if let id, visited.contains(id) {
      issue(.budgetExceeded, ["post", "reference"])
      return .limited(id, reason: .cycle)
    }
    let kind = type(value)
    switch kind {
    case "TweetWithVisibilityResults":
      guard let wrapped = value.at(["tweet"]), wrapped != .null else {
        return .unknown(id, rawType: kind)
      }
      // A wrapper that only carries the observed media interstitial keeps a complete post
      // usable: author, text, declarations and the owner menu remain available, and the media
      // is masked in the view. Any other wrapper or an incomplete body stays limited.
      let warning = PostMediaWarning.decode(value.at(["mediaVisibilityResults"]))
      let onlyMediaVisibility = PostMediaWarning.onlyMediaVisibility(value)
      let reference = try post(wrapped, depth: depth + 1, visited: visited)
      guard case .present(let id) = reference,
        let index = entities.posts.lastIndex(where: { $0.id == id })
      else {
        if let id = reference.identity {
          entities.postViewers.append(
            PostViewerPatch(
              account: context.query.account, post: id, fields: [:],
              visibility: .value(
                .limited(value.at(["interstitial", "text", "text"])?.stringValue))))
        }
        return reference
      }
      // Completeness comes from the normalized patch, not a second field-priority helper:
      // a higher-priority null author or text is already reflected there.
      let normalized = entities.posts[index]
      let complete: Bool
      if case .value = normalized.author, case .value = normalized.content {
        complete = true
      } else {
        complete = false
      }
      if !onlyMediaVisibility || warning == nil || !complete { restrictedPosts.insert(id) }
      if onlyMediaVisibility, complete, let warning, !restrictedPosts.contains(id) {
        entities.posts[index].mediaWarning = .value(warning)
        return reference
      }
      entities.postViewers.append(
        PostViewerPatch(
          account: context.query.account, post: id, fields: [:],
          visibility: .value(.limited(value.at(["interstitial", "text", "text"])?.stringValue))))
      return reference
    case "TweetUnavailable":
      if let id {
        entities.postViewers.append(
          PostViewerPatch(
            account: context.query.account, post: id, fields: [:],
            visibility: .value(.unavailable(value.at(["message"])?.stringValue))))
      }
      return .unavailable(id, reason: value.at(["message"])?.stringValue)
    case "TweetTombstone":
      if let id {
        entities.postViewers.append(
          PostViewerPatch(
            account: context.query.account, post: id, fields: [:],
            visibility: .value(.unavailable("tombstone"))))
      }
      return .tombstone(
        id,
        text: value.at(["tombstone", "text", "text"])?.stringValue
          ?? value.at(["tombstone", "text"])?.stringValue)
    case "Tweet", "TweetPreviewDisplay", nil: break
    default:
      issue(.unknownType, ["post", "__typename"])
      return .unknown(id, rawType: kind)
    }
    guard let id else {
      issue(.missingIdentity, ["post", "rest_id"])
      return .unknown(nil, rawType: kind)
    }
    var next = visited
    next.insert(id)
    var patch = PostPatch(id: id)
    let author = pick(value, WirePaths.postAuthor, diagnoseConflict: false)
    if let author {
      if author == .null {
        patch.author = .null
      } else if let user = user(author) {
        patch.author = .value(user)
      }
    } else if let raw = value.at(["legacy", "user_id_str"])?.stringValue, !raw.isEmpty {
      patch.author = .value(UserIdentity(userID: raw))
    }
    let text = pick(
      value, WirePaths.postText)
    let revision = context.responseRevision + ":" + id.postID + ":plain"
    if text == .null {
      patch.content = .null
    } else if let text = text?.stringValue {
      let textPath = WirePaths.postText.first { value.at($0) != nil }
      patch.content = .value(
        .plain(
          document(
            text: text, root: value, revision: revision, note: false,
            decodesLegacyEntities: textPath == ["legacy", "full_text"])))
    }
    let note = value.at(["note_tweet", "note_tweet_results", "result"])
    if let noteText = note?.at(["text"])?.stringValue, let note {
      patch.content = .value(
        .note(
          document(
            text: noteText, root: note,
            revision: context.responseRevision + ":" + id.postID + ":note", note: true)))
    }
    patch.editHistory = editHistory(value, post: id)
    patch.articlePreview = article(value, post: id)
    patch.communityNote = communityNote(value, post: id)
    let date = pick(
      value, [["details", "created_at_ms"], ["legacy", "created_at"], ["created_at"]])
    let formatter = dateParser
    patch.createdAt = field(date, path: ["details", "created_at_ms"]) { raw in
      if let ms = raw.integerValue { return Date(timeIntervalSince1970: Double(ms) / 1000) }
      guard let text = raw.stringValue else { return nil }
      return formatter.date(from: text)
    }
    let source = pick(value, [["source"], ["legacy", "source"]])
    patch.source = field(source, path: ["source"]) { $0.stringValue.map(SourceHTML.displayText) }
    let countFields: [(PostCount, String)] = [
      (.likes, "favorite_count"), (.reposts, "retweet_count"), (.replies, "reply_count"),
      (.quotes, "quote_count"), (.bookmarks, "bookmark_count"),
    ]
    for (kind, key) in countFields {
      let raw = pick(value, [["counts", key], ["legacy", key], [key]])
      patch.counts[kind] = count(raw, path: ["counts", key])
    }
    patch.counts[.views] = count(value.at(["views", "count"]), path: ["views", "count"])
    var viewer: [PostViewerField: FieldInput<Bool>] = [:]
    for (kind, key) in [
      (PostViewerField.liked, "favorited"), (.reposted, "retweeted"), (.bookmarked, "bookmarked"),
    ] {
      let raw = pick(value, [["perspective", key], ["legacy", key], [key]])
      viewer[kind] = boolean(raw, path: ["perspective", key])
    }
    let visibility: FieldInput<PostVisibility>
    if case .value = patch.author, case .value = patch.content {
      visibility = .value(.visible)
    } else {
      visibility = .missing
    }
    var viewerPatch = PostViewerPatch(
      account: context.query.account, post: id, fields: viewer, visibility: visibility)
    viewerPatch.conversationMuted =
      ConversationMuteField.value(value).map(FieldInput.value) ?? .missing
    entities.postViewers.append(viewerPatch)
    patch.media = media(value, post: id)
    let sensitive = [value.at(["possibly_sensitive"]), value.at(["legacy", "possibly_sensitive"])]
      .compactMap { $0?.boolValue }
    patch.possiblySensitive =
      sensitive.contains(true)
      ? .value(true) : (sensitive.contains(false) ? .value(false) : .missing)
    if case .value = patch.author, case .value = patch.content, context.query.timeline == .post {
      patch.sensitiveReadComplete = true
    }
    patch.card = card(value.at(["card"]))
    if let quote = pick(value, Self.quotePaths) {
      let declared = value.at(["legacy", "quoted_status_id_str"])?.stringValue
        .flatMap { $0.isEmpty ? nil : PostIdentity(postID: $0) }
      if declared != nil
        && (quote == .null || quote.objectValue?.isEmpty == true
          || quote.at(["result"])?.objectValue?.isEmpty == true)
      {
        patch.quote = .value(.unavailable(declared, reason: nil))
      } else {
        let reference = quote == .null ? nil : try post(quote, depth: depth + 1, visited: next)
        if let declared, let actual = reference?.identity, declared != actual {
          issue(.invalidItem, ["quoted_status_result", "rest_id"])
          patch.quote = .value(.unavailable(declared, reason: nil))
        } else {
          patch.quote = reference.map(FieldInput.value) ?? .null
        }
      }
    }
    if let repost = pick(
      value,
      WirePaths.postRepost)
    {
      patch.repost =
        repost == .null ? .null : .value(try post(repost, depth: depth + 1, visited: next))
    }
    let reply = pick(
      value, [["reply_to_results", "rest_id"], ["legacy", "in_reply_to_status_id_str"]])
    patch.replyTo = field(reply, path: ["reply_to_results", "rest_id"]) {
      $0.stringValue.flatMap { $0.isEmpty ? nil : PostIdentity(postID: $0) }
    }
    patch.replyAuthor = field(
      value.at(["legacy", "in_reply_to_user_id_str"]),
      path: ["legacy", "in_reply_to_user_id_str"]
    ) {
      $0.stringValue.flatMap { $0.isEmpty ? nil : UserIdentity(userID: $0) }
    }
    patch.conversation = field(
      value.at(["legacy", "conversation_id_str"]),
      path: ["legacy", "conversation_id_str"]
    ) {
      $0.stringValue.flatMap { $0.isEmpty ? nil : PostIdentity(postID: $0) }
    }
    patch.translatable = boolean(value.at(["is_translatable"]), path: ["is_translatable"])
    patch.translation = translation(value.at(["grok_translated_post_with_availability"]))
    if let rawLang = pick(value, [["legacy", "lang"], ["lang"]])?.stringValue,
      let normalizedLang = TranslationSkipLanguages.normalizeCode(rawLang)
    {
      patch.language = .value(normalizedLang)
    }
    // A full Tweet omits the field when it has no declaration. A preview/partial object did
    // not state the field at all; keeping `.missing` preserves the last read label.
    patch.disclosure =
      kind == "TweetPreviewDisplay"
      ? ContentDisclosure.decode(value.at(["content_disclosure"]))
      : ContentDisclosure.decodeTweet(value)
    entities.posts.append(patch)
    if restrictedPosts.contains(id) {
      entities.postViewers.append(
        PostViewerPatch(
          account: context.query.account, post: id, fields: [:],
          visibility: .value(.limited(nil))))
    }
    return .present(id)
  }
}
