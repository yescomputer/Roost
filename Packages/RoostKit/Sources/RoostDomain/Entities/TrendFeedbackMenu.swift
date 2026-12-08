public enum TrendFeedbackKind: String, Sendable, CaseIterable, Codable {
  case irrelevant = "trend_irrelevant_content_feedback_key"
  case spam = "trend_spam_feedback_key"
  case abusive = "trend_abusive_feedback_key"
  case notInterested = "trend_not_interested_in_this_feedback_key"
  case duplicate = "trend_duplicate_feedback_key"
  case harmful = "trend_abusive_or_harmful_feedback_key"
}

public struct TrendFeedbackMenu: Sendable, Equatable {
  public struct Choice: Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: TrendFeedbackKind
    public let type: String
    public let prompt: String
    public let confirmation: String

    public init(
      id: String,
      kind: TrendFeedbackKind,
      type: String,
      prompt: String,
      confirmation: String
    ) {
      self.id = id
      self.kind = kind
      self.type = type
      self.prompt = prompt
      self.confirmation = confirmation
    }
  }
  public let metadata: String
  public let choices: [Choice]

  public init(metadata: String, choices: [Choice]) {
    self.metadata = metadata
    self.choices = choices
  }
}
