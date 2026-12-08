/// Ephemeral server choices. Neither the tree nor its opaque request is encoded into caches.
public nonisolated struct TimelineFeedback: Sendable, Equatable, Hashable {
  public struct Action: Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let type: String
    public let prompt: String
    public let confirmation: String
    public let childKeys: [String]
    public let hasUndo: Bool
    public let encodedFeedbackRequest: String?
    public let percentEncodedQuery: String

    public init(
      id: String,
      type: String,
      prompt: String,
      confirmation: String,
      childKeys: [String],
      hasUndo: Bool,
      encodedFeedbackRequest: String?,
      percentEncodedQuery: String
    ) {
      self.id = id
      self.type = type
      self.prompt = prompt
      self.confirmation = confirmation
      self.childKeys = childKeys
      self.hasUndo = hasUndo
      self.encodedFeedbackRequest = encodedFeedbackRequest
      self.percentEncodedQuery = percentEncodedQuery
    }
  }
  public let roots: [String]
  public let actions: [String: Action]

  public init(roots: [String], actions: [String: Action]) {
    self.roots = roots
    self.actions = actions
  }
}
