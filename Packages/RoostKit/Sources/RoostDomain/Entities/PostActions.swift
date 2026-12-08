public nonisolated struct PostAnalytics: Sendable, Equatable {
  public struct Metric: Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let value: Int64?
    public init(name: String, value: Int64?) {
      self.name = name
      self.value = value
    }
    /// A missing source value never establishes a zero, regardless of the metric's name.
    public var display: String { value.map(String.init) ?? "—" }
  }
  public let metrics: [Metric]
  public init(metrics: [Metric]) {
    self.metrics = metrics
  }
}
