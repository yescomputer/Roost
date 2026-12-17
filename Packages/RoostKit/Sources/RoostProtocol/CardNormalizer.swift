import Foundation
import RoostDomain
import RoostIdentity
import RoostLinks
import RoostText

extension NormalizationState {
  mutating func card(_ raw: JSONValue?) -> FieldInput<PostCard> {
    guard let raw else { return .missing }
    if raw == .null { return .null }
    guard raw.objectValue != nil else {
      issue(.invalidItem, ["card"])
      return .missing
    }
    // ID-only card stubs contain no preview. Do not infer one from an identifier.
    guard let legacy = raw.at(["legacy"]) else { return .missing }
    if legacy == .null { return .null }
    switch legacy.at(["name"])?.stringValue {
    case "poll2choice_text_only":
      return pollCard(legacy, name: "poll2choice_text_only", choiceCount: 2)
    case "poll3choice_text_only":
      return pollCard(legacy, name: "poll3choice_text_only", choiceCount: 3)
    case "poll4choice_text_only":
      return pollCard(legacy, name: "poll4choice_text_only", choiceCount: 4)
    case "1906814671912599552:poll_choice_images":
      return choiceImagePollCard(legacy)
    default: break
    }
    guard legacy.objectValue != nil,
      let url = SafeTextURL.parse(legacy.at(["url"])?.stringValue)
    else {
      issue(.invalidItem, ["card", "url"])
      return .missing
    }
    let name = legacy.at(["name"])?.stringValue ?? "unknown"
    let kind: PostCard.Kind
    switch name {
    case "summary": kind = .summary
    case "summary_large_image": kind = .summaryLargeImage
    case "3691233323:audiospace": kind = .audioSpace
    case "745291183405076480:broadcast", "broadcast": kind = .broadcast
    default:
      issue(.unknownType, ["card", "name"])
      return .value(PostCard(kind: .unknown(name), url: url))
    }
    guard let bindings = cardBindings(legacy) else {
      return .value(PostCard(kind: kind, url: url))
    }
    let title =
      kind == .broadcast
      ? (cardString(bindings["broadcast_title"], key: "broadcast_title")
        ?? cardString(bindings["title"], key: "title"))
      : cardString(bindings["title"], key: "title")
    let summary =
      kind == .broadcast
      ? (cardString(bindings["description"], key: "description")
        ?? cardString(bindings["broadcaster_display_name"], key: "broadcaster_display_name"))
      : cardString(bindings["description"], key: "description")
    let targetID: String? =
      switch kind {
      case .audioSpace:
        cardTargetID(bindings["id"], key: "id")
      case .broadcast:
        cardTargetID(bindings["id"], key: "id")
          ?? cardTargetID(bindings["broadcast_id"], key: "broadcast_id")
      default: nil
      }
    // legacy.url is the observed destination. A display domain or vanity URL is never a target.
    if let duplicate = cardString(bindings["card_url"], key: "card_url"),
      SafeTextURL.parse(duplicate) != url
    {
      issue(.aliasConflict, ["card", "card_url"])
    }
    let imageKeys: [String] =
      switch kind {
      case .summary:
        ["thumbnail_image", "thumbnail_image_large"]
      case .broadcast:
        [
          "broadcast_thumbnail_x_large", "broadcast_thumbnail_large", "broadcast_thumbnail",
          "summary_photo_image_large", "summary_photo_image", "thumbnail_image_large",
          "thumbnail_image",
        ]
      default:
        [
          "summary_photo_image_large", "summary_photo_image", "photo_image_full_size_large",
          "photo_image_full_size", "thumbnail_image_large", "thumbnail_image",
        ]
      }
    var image: PostCard.Image?
    for key in imageKeys {
      guard let value = bindings[key] else { continue }
      guard value.at(["type"]) == .string("IMAGE"),
        let details = value.at(["image_value"]), details.objectValue != nil,
        let imageURL = SafeTextURL.parse(details.at(["url"])?.stringValue),
        imageURL.scheme?.lowercased() == "https"
      else {
        issue(.invalidItem, ["card", key])
        continue
      }
      let alt =
        details.at(["alt"])?.stringValue
        ?? cardString(bindings["summary_photo_image_alt_text"], key: "summary_photo_image_alt_text")
        ?? cardString(
          bindings["photo_image_full_size_alt_text"], key: "photo_image_full_size_alt_text")
      image = PostCard.Image(
        url: imageURL, width: cardDimension(details.at(["width"]), key: key),
        height: cardDimension(details.at(["height"]), key: key), alt: alt)
      break
    }
    return .value(
      PostCard(
        kind: kind, url: url, title: title, summary: summary, image: image, targetID: targetID,
        domain: cardDomain(bindings)))
  }

  /// The site name a card shows instead of its `t.co` host: `vanity_url`, else `domain`. Only a
  /// bare host survives, lowercased and without `www.`; it is display text, never a target.
  private mutating func cardDomain(_ bindings: [String: JSONValue]) -> String? {
    for key in ["vanity_url", "domain"] {
      guard let value = cardString(bindings[key], key: key) else { continue }
      if let host = Self.displayDomain(value) { return host }
      issue(.invalidItem, ["card", key])
    }
    return nil
  }

  static func displayDomain(_ raw: String) -> String? {
    var host = raw.trimmingCharacters(in: .whitespaces).lowercased()
    if host.hasPrefix("www.") { host.removeFirst(4) }
    guard host.utf8.count <= 253, host.contains("."), !host.hasPrefix("."), !host.hasSuffix("."),
      !host.contains(".."),
      host.unicodeScalars.allSatisfy({
        CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-"
      })
    else { return nil }
    return host
  }

  private mutating func cardTargetID(_ raw: JSONValue?, key: String) -> String? {
    guard let value = cardString(raw, key: key) else { return nil }
    guard value.utf8.count <= 128, !value.contains("/"), !value.contains("\\"),
      value != ".", value != "..",
      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else {
      issue(.invalidItem, ["card", key])
      return nil
    }
    return value
  }

  mutating func cardBindings(_ legacy: JSONValue, rejectingMalformed: Bool = false) -> [String:
    JSONValue]?
  {
    guard let values = legacy.at(["binding_values"])?.arrayValue else {
      issue(.invalidItem, ["card", "binding_values"])
      return nil
    }
    guard values.count <= 128 else {
      issue(.budgetExceeded, ["card", "binding_values"])
      return nil
    }
    var bindings: [String: JSONValue] = [:]
    var seen: Set<String> = []
    var malformed = false
    for item in values {
      guard let key = item.at(["key"])?.stringValue else {
        issue(.invalidItem, ["card", "binding_values"])
        malformed = true
        continue
      }
      // Even a malformed value claims its key. No occurrence of a duplicate key wins.
      if !seen.insert(key).inserted {
        bindings.removeValue(forKey: key)
        issue(.aliasConflict, ["card", "binding_values"])
        malformed = true
        continue
      }
      guard let value = item.at(["value"]), value.objectValue != nil else {
        issue(.invalidItem, ["card", "binding_values"])
        malformed = true
        continue
      }
      bindings[key] = value
    }
    return rejectingMalformed && malformed ? nil : bindings
  }

  mutating func cardString(_ raw: JSONValue?, key: String) -> String? {
    guard let raw else { return nil }
    guard raw.at(["type"]) == .string("STRING"),
      let text = raw.at(["string_value"])?.stringValue
    else {
      issue(.invalidItem, ["card", key])
      return nil
    }
    return text.isEmpty ? nil : text
  }

  private mutating func cardDimension(_ raw: JSONValue?, key: String) -> Int? {
    guard let raw else { return nil }
    guard let value = raw.integerValue.flatMap(Int.init(exactly:)), value > 0 else {
      issue(.invalidItem, ["card", key])
      return nil
    }
    return value
  }
}
