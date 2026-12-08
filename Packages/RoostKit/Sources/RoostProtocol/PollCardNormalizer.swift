import Foundation
import RoostDomain
import RoostIdentity
import RoostLinks
import RoostText

extension NormalizationState {
  mutating func choiceImagePollCard(_ legacy: JSONValue) -> FieldInput<PostCard> {
    guard let bindings = cardBindings(legacy, rejectingMalformed: true),
      let count = cardString(bindings["choice_count"], key: "choice_count"),
      ["2", "3", "4"].contains(count), let choiceCount = Int(count)
    else {
      issue(.invalidItem, ["card", "choice_count"])
      return .missing
    }
    return pollCard(
      legacy, name: "1906814671912599552:poll_choice_images", choiceCount: choiceCount,
      choiceImages: true)
  }

  /// Text-card counts come from the exact name; choice-image counts come from their typed binding.
  mutating func pollCard(
    _ legacy: JSONValue, name: String, choiceCount: Int, choiceImages: Bool = false
  ) -> FieldInput<
    PostCard
  > {
    guard let bindings = cardBindings(legacy, rejectingMalformed: choiceImages) else {
      return .missing
    }
    guard let url = SafeTextURL.parse(cardString(bindings["card_url"], key: "card_url")) else {
      issue(.invalidItem, ["card", "card_url"])
      return .missing
    }
    func fallback() -> FieldInput<PostCard> {
      .value(PostCard(kind: .unknown(name), url: url))
    }
    guard let id = legacy.at(["url"])?.stringValue, id.utf8.count <= 2048,
      id.hasPrefix("card://"), id.count > 7,
      !id.unicodeScalars.contains(where: {
        CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0)
      })
    else {
      issue(.invalidItem, ["card", "url"])
      return fallback()
    }
    let keys = (1...choiceCount).map { "choice\($0)" }
    guard
      !bindings.keys.contains(where: { binding in
        if choiceImages
          && (binding == "choice_count"
            || (1...4).contains(where: { binding == "choice\($0)_count" }))
        {
          return false
        }
        return binding.hasPrefix("choice") && !keys.contains { binding.hasPrefix($0 + "_") }
      })
    else {
      issue(.invalidItem, ["card", "binding_values"])
      return fallback()
    }
    var choices: [PostPoll.Choice] = []
    for key in keys {
      guard let label = cardString(bindings[key + "_label"], key: key + "_label"),
        label.utf8.count <= 4096,
        !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        !choiceImages
          || !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      else {
        issue(.invalidItem, ["card", key + "_label"])
        return fallback()
      }
      let image = choiceImages ? pollChoiceImage(bindings, choice: key) : nil
      guard !choiceImages || image != nil else { return fallback() }
      choices.append(
        PostPoll.Choice(
          id: key, label: label, votes: pollInteger(bindings[key + "_count"], key: key + "_count"),
          image: image))
    }
    let final: Bool?
    if let binding = bindings["counts_are_final"] {
      if binding.at(["type"]) == .string("BOOLEAN"),
        let value = binding.at(["boolean_value"])?.boolValue
      {
        final = value
      } else {
        issue(.invalidItem, ["card", "counts_are_final"])
        final = nil
      }
    } else {
      final = nil
    }
    let duration = pollInteger(bindings["duration_minutes"], key: "duration_minutes", minimum: 1)
    let api = cardString(bindings["api"], key: "api")
    var selected: String?
    let hasSelectionBinding =
      legacy.at(["binding_values"])?.arrayValue?.contains {
        $0.at(["key"]) == .string("selected_choice")
      } ?? false
    var selectionIsValid = !hasSelectionBinding || bindings["selected_choice"] != nil
    if let raw = bindings["selected_choice"] {
      if let value = cardString(raw, key: "selected_choice"),
        let index = (1...choiceCount).first(where: { String($0) == value })
      {
        selected = "choice\(index)"
      } else {
        selectionIsValid = false
        issue(.invalidItem, ["card", "selected_choice"])
      }
    }
    var endsAt: Date?
    if let text = cardString(bindings["end_datetime_utc"], key: "end_datetime_utc") {
      let formatter = ISO8601DateFormatter()
      if text.utf8.count == 20, let date = formatter.date(from: text),
        formatter.string(from: date) == text
      {
        endsAt = date
      } else {
        issue(.invalidItem, ["card", "end_datetime_utc"])
      }
    }
    return .value(
      PostCard(
        kind: .poll, url: url,
        poll: PostPoll(
          id: id, choices: choices, endsAt: endsAt, durationMinutes: duration,
          countsAreFinal: final,
          name: name, api: api, selectedChoiceID: selected,
          selectionIsValid: selectionIsValid
        )))
  }

  private mutating func pollChoiceImage(_ bindings: [String: JSONValue], choice: String) -> PostCard
    .Image?
  {
    // The large variant is sufficient for the option row; other observed variants remain fallbacks.
    for suffix in ["_large", "_x_large", "", "_original", "_small"] {
      let key = choice + "_image" + suffix
      guard let raw = bindings[key] else { continue }
      guard raw.at(["type"]) == .string("IMAGE"),
        let details = raw.at(["image_value"]), details.objectValue != nil,
        let text = details.at(["url"])?.stringValue, text.utf8.count <= 4096,
        !text.unicodeScalars.contains(where: {
          CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0)
        }),
        let url = SafeTextURL.parse(text), url.scheme?.lowercased() == "https",
        let width = details.at(["width"])?.integerValue.flatMap(Int.init(exactly:)),
        let height = details.at(["height"])?.integerValue.flatMap(Int.init(exactly:)),
        (1...32768).contains(width), (1...32768).contains(height)
      else {
        issue(.invalidItem, ["card", key])
        continue
      }
      return PostCard.Image(url: url, width: width, height: height, alt: nil)
    }
    issue(.invalidItem, ["card", choice + "_image"])
    return nil
  }

  private mutating func pollInteger(_ raw: JSONValue?, key: String, minimum: Int = 0) -> Int? {
    guard let raw else { return nil }
    guard let text = cardString(raw, key: key), !text.isEmpty,
      text.utf8.allSatisfy({ (48...57).contains($0) }),
      let value = Int(text), value >= minimum
    else {
      issue(.invalidItem, ["card", key])
      return nil
    }
    return value
  }
}
