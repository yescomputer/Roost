public import Foundation

/// Account-scoped card snapshot. Counts and the viewer's selection come from the server.
public struct PostPoll: Sendable, Equatable, Codable {
  public struct Choice: Sendable, Equatable, Codable, Identifiable {
    /// Binding identity within this card, not a numeric remote ID or a vote parameter.
    public let id: String
    public let label: String
    /// A missing or invalid counter remains unknown.
    public let votes: Int?
    /// Choice media belongs to the card, separate from a post's ordinary attachments.
    public let image: PostCard.Image?
    public init(id: String, label: String, votes: Int? = nil, image: PostCard.Image? = nil) {
      self.id = id
      self.label = label
      self.votes = votes
      self.image = image
    }
  }
  /// Opaque card URI, never a navigation or request destination.
  public let id: String
  public let choices: [Choice]
  public let endsAt: Date?
  public let durationMinutes: Int?
  /// Only the server's explicit BOOLEAN binding; elapsed time does not manufacture final counts.
  public let countsAreFinal: Bool?
  /// Exact card name and API binding. Older caches lack these and remain read-only.
  public let name: String?
  public let api: String?
  public let selectedChoiceID: String?
  /// False for malformed selection bindings; nil for older caches that did not parse selection.
  public let selectionIsValid: Bool?
  public var isChoiceImagePoll: Bool { name == "1906814671912599552:poll_choice_images" }
  public init(
    id: String, choices: [Choice], endsAt: Date? = nil, durationMinutes: Int? = nil,
    countsAreFinal: Bool? = nil, name: String? = nil, api: String? = nil,
    selectedChoiceID: String? = nil, selectionIsValid: Bool? = nil
  ) {
    self.id = id
    self.choices = choices
    self.endsAt = endsAt
    self.durationMinutes = durationMinutes
    self.countsAreFinal = countsAreFinal
    self.name = name
    self.api = api
    self.selectedChoiceID = selectedChoiceID
    self.selectionIsValid = selectionIsValid
  }

  /// A confirmation is irreversible for the same card; a partial/stale read cannot unvote it.
  public func preservingSelection(from old: PostPoll?) -> PostPoll {
    guard selectedChoiceID == nil, let old, old.id == id,
      let selected = old.selectedChoiceID, choices.contains(where: { $0.id == selected })
    else { return self }
    if isChoiceImagePoll {
      guard old.name == name, old.api == api,
        choices.map(\.id) == old.choices.map(\.id),
        choices.map(\.label) == old.choices.map(\.label),
        choices.map(\.image) == old.choices.map(\.image)
      else { return self }
    }
    return selecting(selected)
  }

  public func selecting(_ choice: String) -> PostPoll {
    PostPoll(
      id: id, choices: choices, endsAt: endsAt, durationMinutes: durationMinutes,
      countsAreFinal: countsAreFinal, name: name, api: api,
      selectedChoiceID: choice, selectionIsValid: true)
  }
  public var totalVotes: Int? {
    guard !choices.isEmpty else { return nil }
    var total = 0
    for choice in choices {
      guard let votes = choice.votes, votes >= 0 else { return nil }
      let sum = total.addingReportingOverflow(votes)
      guard !sum.overflow else { return nil }
      total = sum.partialValue
    }
    return total
  }
  /// Presentation only: complete loaded counts never grant voting access or mark a selection.
  public var canPreviewResults: Bool {
    (2...4).contains(choices.count) && Set(choices.map(\.id)).count == choices.count
      && countsAreFinal == false && selectedChoiceID == nil && selectionIsValid == true
      && totalVotes != nil
  }
}
