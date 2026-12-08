import Foundation
import RoostDomain
import RoostIdentity
import RoostLinks
import RoostText

extension NormalizationState {
  mutating func article(_ value: JSONValue, post: PostIdentity) -> FieldInput<ArticlePreview> {
    guard let wrapper = value.at(["article"]), wrapper != .null else {
      return value.at(["article"]) == .null || isFreshReadingDetail(post) ? .null : .missing
    }
    guard let raw = wrapper.at(["article_results", "result"]),
      let id = raw.at(["rest_id"])?.stringValue, !id.isEmpty, id.utf8.count <= 256
    else {
      issue(.invalidItem, ["article", "article_results"])
      // A response with an empty result cannot leave an earlier full article on screen.
      return .null
    }
    let title = raw.at(["title"])?.stringValue.flatMap { $0.utf16.count <= 4096 ? $0 : nil }
    let preview = raw.at(["preview_text"])?.stringValue.flatMap {
      $0.utf16.count <= 65_536 ? $0 : nil
    }
    func result(_ body: ArticleBody?, _ status: ArticleReadingStatus) -> FieldInput<ArticlePreview>
    {
      .value(
        ArticlePreview(
          id: id, title: title, preview: preview, body: body,
          readingStatus: status, fetchedAt: context.fetchedAt))
    }
    guard let state = raw.at(["content_state"]), state != .null else {
      return result(nil, .summary)
    }
    guard let blocks = state.at(["blocks"])?.arrayValue, !blocks.isEmpty, blocks.count <= 2048,
      let map = state.at(["entityMap"])?.arrayValue, map.count <= 4096,
      raw.at(["media_entities"]) == nil || raw.at(["media_entities"])?.arrayValue != nil,
      (raw.at(["media_entities"])?.arrayValue?.count ?? 0) <= 512
    else {
      issue(.invalidItem, ["article", "content_state"])
      return result(nil, .unavailable)
    }
    let rawMedia = raw.at(["media_entities"])?.arrayValue ?? []
    let mediaList: [Media]
    if case .value(let items) = media(.object(["media_entities": .array(rawMedia)]), post: post) {
      mediaList = items
    } else {
      mediaList = []
    }
    var byID: [String: Media] = [:]
    for item in mediaList {
      if case .remote(let id) = item.id { byID[id] = item }
    }
    var entities: [String: JSONValue] = [:]
    var complete = true
    for entity in map {
      guard let key = entity.at(["key"])?.stringValue,
        let value = entity.at(["value"]), entities[key] == nil
      else {
        complete = false
        continue
      }
      entities[key] = value
    }
    var output: [ArticleBlock] = []
    var totalText = 0
    var ordinal = 0
    for (index, block) in blocks.enumerated() {
      guard let text = block.at(["text"])?.stringValue else {
        complete = false
        continue
      }
      totalText += text.utf16.count
      guard totalText <= 1_048_576 else {
        issue(.budgetExceeded, ["article", "blocks"])
        return result(nil, .unavailable)
      }
      let kind: ArticleBlock.Kind
      switch block.at(["type"])?.stringValue {
      case "unstyled": kind = .paragraph
      case "header-one", "header-two", "header-three": kind = .heading
      case "unordered-list-item": kind = .bullet
      case "ordered-list-item": kind = .numbered
      case "blockquote": kind = .quote
      case "code-block": kind = .code
      case "atomic": kind = .media
      default:
        kind = .unsupported
        complete = false
      }
      ordinal = kind == .numbered ? ordinal + 1 : 0
      let headingLevel = ["header-one": 1, "header-two": 2, "header-three": 3][
        block.at(["type"])?.stringValue ?? ""]
      let revision = context.responseRevision + ":article:" + id + ":" + String(index)
      var decorations: [TextEntity] = []
      var attachments: [Media] = []
      var sources: [ReadingSource] = []
      var embeddedPost: PostIdentity? = nil
      let ranges = block.at(["entityRanges"])?.arrayValue ?? []
      if ranges.count > 4096 { complete = false }
      for range in ranges.prefix(4096) {
        let key =
          range.at(["key"])?.integerValue.map(String.init)
          ?? range.at(["key"])?.stringValue
        guard let key, let entity = entities[key] else {
          complete = false
          continue
        }
        switch entity.at(["type"])?.stringValue {
        case "LINK":
          guard let url = SafeTextURL.parse(entity.at(["data", "url"])?.stringValue) else {
            complete = false
            continue
          }
          if let offsets = articleOffsets(range, text: text) {
            decorations.append(
              TextEntity(
                range: offsets, kind: .url, textRevision: revision,
                rawURL: url.absoluteString))
          } else {
            sources.append(ReadingSource(url: url, label: url.host ?? url.absoluteString))
            issue(.invalidItem, ["article", "entityRanges"])
          }
        case "MEDIA":
          let items = entity.at(["data", "mediaItems"])?.arrayValue ?? []
          if items.isEmpty || items.count > 512 { complete = false }
          for item in items.prefix(512) {
            if let id = item.at(["mediaId"])?.stringValue, let media = byID[id] {
              attachments.append(media)
            } else {
              complete = false
            }
          }
        case "TWEET":
          let rawID =
            entity.at(["data", "tweetId"])?.stringValue
            ?? entity.at(["data", "tweet_id"])?.stringValue
          if let tweetID = rawID, !tweetID.isEmpty, tweetID.utf8.count <= 64,
            tweetID.allSatisfy({
              $0.isASCII && ($0.isNumber || $0.isLetter || $0 == "_" || $0 == "-")
            })
          {
            embeddedPost = PostIdentity(postID: tweetID)
          } else {
            complete = false
          }
        default: complete = false
        }
      }
      let styles = block.at(["inlineStyleRanges"])?.arrayValue ?? []
      if styles.count > 4096 { complete = false }
      for style in styles.prefix(4096) {
        let styleKind: TextEntityKind?
        switch style.at(["style"])?.stringValue {
        case "BOLD": styleKind = .bold
        case "ITALIC": styleKind = .italic
        case "STRIKETHROUGH": styleKind = .strikethrough
        case "CODE": styleKind = .code
        default:
          styleKind = nil
          complete = false
        }
        if let styleKind, let offsets = articleOffsets(style, text: text) {
          decorations.append(TextEntity(range: offsets, kind: styleKind, textRevision: revision))
        }
      }
      if kind == .media && attachments.isEmpty && embeddedPost == nil { complete = false }
      output.append(
        ArticleBlock(
          id: String(index), kind: kind,
          text: TextDocument(
            rawText: text, textRevision: revision, indexUnit: .utf16,
            entities: decorations), media: attachments, sources: sources,
          ordinal: kind == .numbered ? ordinal : nil, headingLevel: headingLevel,
          embeddedPost: embeddedPost))
    }
    let cover: Media?
    if let rawCover = raw.at(["cover_media"]),
      case .value(let items) = media(.object(["media_entities": .array([rawCover])]), post: post)
    {
      cover = items.first
    } else {
      cover = nil
    }
    return result(ArticleBody(blocks: output, cover: cover), complete ? .full : .incomplete)
  }

  /// Draft.js offsets count UTF-16 code units, so emoji in a paragraph keep its styles and
  /// links. Only a range that would split a surrogate pair is dropped.
  private func articleOffsets(_ raw: JSONValue, text: String) -> TextOffsets? {
    let units = text.utf16
    guard let start = raw.at(["offset"])?.integerValue.flatMap(Int.init(exactly:)),
      let length = raw.at(["length"])?.integerValue.flatMap(Int.init(exactly:)),
      start >= 0, length > 0, start <= units.count, length <= units.count - start,
      !Self.splitsSurrogatePair(units, at: start),
      !Self.splitsSurrogatePair(units, at: start + length),
      Range(NSRange(location: start, length: length), in: text) != nil
    else { return nil }
    return TextOffsets(start, start + length)
  }

  private static func splitsSurrogatePair(_ units: String.UTF16View, at offset: Int) -> Bool {
    guard offset > 0, offset < units.count else { return false }
    return UTF16.isTrailSurrogate(units[units.index(units.startIndex, offsetBy: offset)])
  }
}
