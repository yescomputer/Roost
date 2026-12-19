import Foundation
import RoostDomain
import RoostIdentity
import RoostLinks
import RoostText

extension NormalizationState {
  mutating func document(
    text: String, root: JSONValue, revision: String, note: Bool,
    decodesLegacyEntities: Bool = false, replyPrefix: String? = nil
  )
    -> TextDocument
  {
    let entityRoot =
      note
      ? (root.at(["entity_set"]) ?? .object([:]))
      : (root.at(["legacy", "entities"]) ?? root.at(["entities"]) ?? .object([:]))
    let lists: [(TextEntityKind, JSONValue?)]
    if note {
      lists = [
        (.url, entityRoot.at(["urls"])), (.mention, entityRoot.at(["user_mentions"])),
        (.hashtag, entityRoot.at(["hashtags"])), (.cashtag, entityRoot.at(["symbols"])),
        (.media, entityRoot.at(["media"])),
      ]
    } else {
      lists = [
        (
          .url,
          pick(root, [["url_entities"], ["legacy", "entities", "urls"], ["entities", "urls"]])
        ),
        (
          .mention,
          pick(
            root,
            [
              ["mention_entities"], ["legacy", "entities", "user_mentions"],
              ["entities", "user_mentions"],
            ])
        ),
        (
          .hashtag,
          pick(
            root,
            [
              ["details", "hashtag_entities"], ["legacy", "entities", "hashtags"],
              ["entities", "hashtags"],
            ])
        ),
        (
          .cashtag,
          pick(
            root,
            [
              ["details", "cashtag_entities"], ["legacy", "entities", "symbols"],
              ["entities", "symbols"],
            ])
        ),
        (.media, entityRoot.at(["media"])),
      ]
    }
    var entities: [TextEntity] = []
    for (kind, raw) in lists {
      guard let raw else { continue }
      guard let items = raw.arrayValue else {
        if raw != .null { issue(.invalidItem, ["entities"]) }
        continue
      }
      for item in items {
        guard let range = offsets(item) else {
          issue(.invalidItem, ["entities", "indices"])
          continue
        }
        entities.append(
          TextEntity(
            range: range, kind: kind, textRevision: revision,
            rawURL: item.at(["url"])?.stringValue,
            expandedURL: item.at(["expanded_url"])?.stringValue,
            display: item.at(["display_url"])?.stringValue,
            value: item.at([kind == .mention ? "screen_name" : "text"])?.stringValue,
            targetID: item.at(["id_str"])?.stringValue, associatedAttachment: kind == .media))
      }
    }
    if note, let tags = root.at(["richtext", "richtext_tags"])?.arrayValue {
      for tag in tags {
        guard let start = tag.at(["from_index"])?.integerValue.flatMap(Int.init(exactly:)),
          let end = tag.at(["to_index"])?.integerValue.flatMap(Int.init(exactly:))
        else { continue }
        for raw in tag.at(["richtext_types"])?.arrayValue ?? [] {
          let kind: TextEntityKind?
          switch raw.stringValue?.lowercased() {
          case "bold": kind = .bold
          case "italic": kind = .italic
          case "strikethrough": kind = .strikethrough
          case "code": kind = .code
          default: kind = nil
          }
          if let kind {
            entities.append(
              TextEntity(range: TextOffsets(start, end), kind: kind, textRevision: revision))
          } else {
            issue(.unknownType, ["richtext", "richtext_types"])
          }
        }
      }
    }
    return TextDocument(
      rawText: text, textRevision: revision, indexUnit: profile.indexUnit, entities: entities,
      displayEdits: decodesLegacyEntities
        ? legacyEntityEdits(text, revision: revision, entities: entities) : [],
      replyPrefix: replyPrefix)
  }

  /// A nested reply can address several ancestors. Only hide complete handles before
  /// the declared start. The end can exclude attachment links, which render separately.
  func replyRecipients(in text: String, displayRange: JSONValue?) -> String? {
    guard let bounds = displayRange?.arrayValue, bounds.count == 2,
      let start = bounds[0].integerValue.flatMap(Int.init(exactly:)),
      let end = bounds[1].integerValue.flatMap(Int.init(exactly:)),
      let range = TextCoordinates.utf16(TextOffsets(start, end), in: text, unit: profile.indexUnit)
    else { return nil }
    if range.start == 0 { return "" }
    let prefix = text.prefix(upTo: String.Index(utf16Offset: range.start, in: text))
    guard prefix.first == "@", prefix.last?.isWhitespace == true,
      prefix.split(whereSeparator: \.isWhitespace).allSatisfy({
        $0.first == "@" && LinkGrammar.validUsername(String($0.dropFirst()))
      })
    else { return nil }
    return String(prefix)
  }

  /// Observed legacy.full_text escapes &amp;, &lt; and &gt;, including real Home text.
  /// Decode these tokens once for display; never interpret HTML.
  /// Keep wire text and entity offsets unchanged; TextRenderer remaps them after display edits.
  /// Other fields, other named/numeric entities and decoded text retain their own contracts.
  private func legacyEntityEdits(_ text: String, revision: String, entities: [TextEntity])
    -> [TextEdit]
  {
    let length = profile.indexUnit == .utf16 ? text.utf16.count : text.unicodeScalars.count
    // URL/media display replacements own these ranges. Never compete with their own text edits.
    let protected = entities.filter {
      [.url, .media, .quote].contains($0.kind) && $0.range.start >= 0
        && $0.range.end > $0.range.start && $0.range.end <= length
    }.map(\.range).sorted { $0.start < $1.start }
    var protectedIndex = 0
    var start = text.startIndex
    var offset = 0
    var edits: [TextEdit] = []
    while let range = text.range(
      of: "&(?:amp|lt|gt);", options: .regularExpression, range: start..<text.endIndex)
    {
      offset +=
        profile.indexUnit == .utf16
        ? text.utf16.distance(from: start, to: range.lowerBound)
        : text.unicodeScalars.distance(from: start, to: range.lowerBound)
      let end = offset + text[range].utf16.count
      while protectedIndex < protected.count, protected[protectedIndex].end <= offset {
        protectedIndex += 1
      }
      if protectedIndex == protected.count || protected[protectedIndex].start >= end {
        let replacement =
          switch text[range] {
          case "&lt;": "<"
          case "&gt;": ">"
          default: "&"
          }
        edits.append(
          TextEdit(
            range: TextOffsets(offset, end), replacement: replacement, textRevision: revision))
      }
      offset = end
      start = range.upperBound
    }
    return edits
  }

  func offsets(_ value: JSONValue) -> TextOffsets? {
    guard let indices = value.at(["indices"])?.arrayValue, indices.count == 2,
      let start = indices[0].integerValue.flatMap(Int.init(exactly:)),
      let end = indices[1].integerValue.flatMap(Int.init(exactly:))
    else { return nil }
    return TextOffsets(start, end)
  }

  mutating func media(_ value: JSONValue, post: PostIdentity) -> FieldInput<[Media]> {
    let raw: JSONValue?
    if let modern = pick(value, WirePaths.postMedia) {
      raw = modern
    } else if let extended = value.at(["legacy", "extended_entities", "media"])
      ?? value.at(["extended_entities", "media"]), !(extended.arrayValue?.isEmpty ?? true)
    {
      raw = extended
    } else {
      raw = value.at(["legacy", "entities", "media"]) ?? value.at(["entities", "media"])
    }
    guard let raw else { return .missing }
    if raw == .null { return .missing }
    guard let list = raw.arrayValue else {
      issue(.invalidItem, ["media"])
      return .missing
    }
    var result: [Media] = []
    for (index, item) in list.enumerated() {
      guard item.objectValue != nil else {
        issue(.invalidItem, ["media", String(index)])
        continue
      }
      let media = item.at(["media_results", "result"]) ?? item
      let info = media.at(["media_info"]) ?? item
      let rawType = type(info) ?? item.at(["type"])?.stringValue ?? "unknown"
      let kind: MediaKind
      switch rawType {
      case "ApiImage", "photo": kind = .image
      case "ApiVideo", "video": kind = .video
      case "ApiGif", "animated_gif": kind = .animatedGIF
      default:
        kind = .unknown(rawType)
        issue(.unknownType, ["media", "type"])
      }
      let rawID = media.at(["media_id"])?.stringValue ?? item.at(["id_str"])?.stringValue
      let id =
        rawID.flatMap { $0.isEmpty ? nil : MediaIdentity.remote($0) }
        ?? .temporary(post: post, position: index)
      let preview =
        info.at(["original_img_url"])?.stringValue ?? info.at(["preview_image", "original_img_url"]
        )?.stringValue ?? item.at(["media_url_https"])?.stringValue ?? item.at(["url"])?.stringValue
      let variantsRaw =
        info.at(["variants"])?.arrayValue ?? item.at(["video_info", "variants"])?.arrayValue ?? []
      let variants = variantsRaw.compactMap { variant -> MediaVariant? in
        guard let url = SafeTextURL.parse(variant.at(["url"])?.stringValue) else { return nil }
        let bitrate = (variant.at(["bit_rate"]) ?? variant.at(["bitrate"]))?.integerValue.flatMap(
          Int.init(exactly:))
        return MediaVariant(
          url: url, contentType: variant.at(["content_type"])?.stringValue,
          bitrate: bitrate.flatMap { $0 >= 0 ? $0 : nil })
      }
      func positive(_ raw: JSONValue?) -> Int? {
        raw?.integerValue.flatMap(Int.init(exactly:)).flatMap { $0 > 0 ? $0 : nil }
      }
      result.append(
        Media(
          id: id, kind: kind, previewURL: SafeTextURL.parse(preview),
          alt: info.at(["alt_text"])?.stringValue ?? info.at(["preview_image", "alt_text"])?
            .stringValue ?? item.at(["ext_alt_text"])?.stringValue,
          width: positive(
            info.at(["original_img_width"]) ?? info.at(["preview_image", "original_img_width"])
              ?? item.at(["original_info", "width"])),
          height: positive(
            info.at(["original_img_height"]) ?? info.at(["preview_image", "original_img_height"])
              ?? item.at(["original_info", "height"])),
          durationMilliseconds: positive(
            info.at(["duration_millis"]) ?? item.at(["video_info", "duration_millis"])),
          variants: variants,
          taggedUsers: Self.taggedUsers(item),
          sourceVideo: Self.sourceVideo(item),
          allowDownload: Self.downloadPermission(value, item: item, rawID: rawID),
          downloadPermissionIsComplete: context.query.timeline == .post && rawID != nil
            && preview != nil && !variants.isEmpty
            && value.at(["legacy", "full_text"])?.stringValue != nil
            && value.at(["core", "user_results", "result", "rest_id"])?.stringValue != nil))
    }
    return .value(result)
  }

  /// Tagged people live under `features.all.tags` on both the `entities` and
  /// `extended_entities` copies (observed 2026-10-20). A missing key stays unknown so a
  /// partial object cannot silently erase tags stated elsewhere.
  static func taggedUsers(_ item: JSONValue) -> [MediaTaggedUser]? {
    guard let rows = item.at(["features", "all", "tags"])?.arrayValue else { return nil }
    var result: [MediaTaggedUser] = []
    var seen: Set<String> = []
    for row in rows {
      guard row.at(["type"])?.stringValue == "user",
        let id = row.at(["user_id"])?.stringValue, !id.isEmpty,
        let username = row.at(["screen_name"])?.stringValue,
        let user = MediaTaggedUser(
          user: UserIdentity(userID: id), name: row.at(["name"])?.stringValue,
          username: username),
        seen.insert(user.user.userID).inserted
      else { continue }
      result.append(user)
    }
    return result
  }

  /// A Post Video attachment keeps the source post and author X returned alongside the uploaded
  /// media (`source_status_id_str` / `source_user_id_str`).
  static func sourceVideo(_ item: JSONValue) -> MediaSourceVideo? {
    guard let post = item.at(["source_status_id_str"])?.stringValue, !post.isEmpty,
      let author = item.at(["source_user_id_str"])?.stringValue, !author.isEmpty
    else { return nil }
    let username = item.at(["source_user_results", "result", "core", "screen_name"])?
      .stringValue
    return MediaSourceVideo(
      post: PostIdentity(postID: post), author: UserIdentity(userID: author), username: username)
  }
}
