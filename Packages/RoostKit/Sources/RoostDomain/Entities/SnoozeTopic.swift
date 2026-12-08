/// A server-provided category. The opaque value identifies it; the label is display text.
public struct SnoozeTopic: Sendable, Equatable, Codable, Identifiable {
  public let id: String
  public let label: String
  public let iconName: String
  public init(id: String, label: String, iconName: String) {
    self.id = id
    self.label = label
    self.iconName = iconName
  }
}
