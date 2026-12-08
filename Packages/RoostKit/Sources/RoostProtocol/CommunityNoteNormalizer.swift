import Foundation
import RoostDomain
import RoostIdentity
import RoostLinks
import RoostText

extension NormalizationState {
  static func withoutQuery(_ url: URL) -> URL? {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return nil
    }
    components.query = nil
    components.fragment = nil
    return components.url
  }

  /// Only a fresh focal detail is authoritative about omitted optional reading content.
  func isFreshReadingDetail(_ post: PostIdentity) -> Bool {
    context.query.timeline == .post && context.query.owner == post.postID
      && context.direction == .refresh
  }

  mutating func communityNote(_ value: JSONValue, post: PostIdentity)
    -> FieldInput<CommunityNoteReading>
  {
    let raw = value.at(["birdwatch_pivot"])
    let hasNote = value.at(["has_birdwatch_notes"])?.boolValue
    guard let raw, raw != .null else {
      if hasNote == true { return .value(.unavailable) }
      return hasNote == false || raw == .null || isFreshReadingDetail(post) ? .null : .missing
    }
    guard hasNote != false,
      let id = raw.at(["note", "rest_id"])?.stringValue, !id.isEmpty, id.utf8.count <= 256,
      let title = raw.at(["title"])?.stringValue, !title.isEmpty, title.utf16.count <= 4096,
      let text = raw.at(["subtitle", "text"])?.stringValue, !text.isEmpty,
      text.utf16.count <= 65_536,
      let destination = SafeTextURL.parse(raw.at(["destinationUrl"])?.stringValue),
      destination.scheme == "https",
      ["x.com", "twitter.com"].contains(destination.host?.lowercased() ?? ""),
      destination.pathComponents == ["/", "i", "birdwatch", "n", id],
      // Tracking parameters on the note link are dropped rather than refusing the note.
      let url = Self.withoutQuery(destination)
    else {
      issue(.invalidItem, ["birdwatch_pivot"])
      return .value(.unavailable)
    }
    let footer = raw.at(["footer", "text"])?.stringValue
    let explanation = footer.flatMap { $0.utf16.count <= 8192 ? $0 : nil }
    let refs = raw.at(["subtitle", "entities"])?.arrayValue ?? []
    guard refs.count <= 128 else {
      issue(.budgetExceeded, ["birdwatch_pivot", "subtitle", "entities"])
      return .value(.unavailable)
    }
    let sources = refs.prefix(128).compactMap { item -> ReadingSource? in
      guard item.at(["ref", "type"])?.stringValue == "TimelineUrl",
        item.at(["ref", "urlType"])?.stringValue == "ExternalUrl",
        let url = SafeTextURL.parse(item.at(["ref", "url"])?.stringValue)
      else { return nil }
      let label: String
      // This new response shape has not established non-BMP offset units. Applying ranges
      // only when scalar and UTF-16 offsets coincide avoids attaching a link to wrong words.
      if text.utf16.count == text.unicodeScalars.count,
        let start = item.at(["fromIndex"])?.integerValue.flatMap(Int.init(exactly:)),
        let end = item.at(["toIndex"])?.integerValue.flatMap(Int.init(exactly:)),
        start >= 0, end > start, end <= text.utf16.count,
        let range = Range(NSRange(location: start, length: end - start), in: text)
      {
        label = String(text[range])
      } else {
        label = url.host ?? url.absoluteString
      }
      return ReadingSource(url: url, label: label)
    }
    // Footer references and callToAction lead to contribution/rating flows. Neither is
    // exposed by this public reading feature; the explanatory footer stays plain text.
    return .value(
      .provided(
        CommunityNoteContext(
          id: id, title: title, text: text, explanation: explanation, sources: sources,
          url: url, fetchedAt: context.fetchedAt)))
  }
}
