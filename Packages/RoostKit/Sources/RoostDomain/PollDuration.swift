/// A whole-minute text-poll duration. Bounds follow X's documented composer limits;
/// request profiles still decide which observed forms may actually be sent.
public struct PollDuration: Sendable, Equatable {
  public static let supportedMinutes = 5...(7 * 24 * 60)
  public static let defaultMinutes = 24 * 60

  public enum Component: Sendable { case days, hours, minutes }

  public let totalMinutes: Int
  public var days: Int { totalMinutes / (24 * 60) }
  public var hours: Int { (totalMinutes / 60) % 24 }
  public var minutes: Int { totalMinutes % 60 }

  public init?(totalMinutes: Int) {
    guard Self.supportedMinutes.contains(totalMinutes) else { return nil }
    self.totalMinutes = totalMinutes
  }

  public func value(for component: Component) -> Int {
    switch component {
    case .days: days
    case .hours: hours
    case .minutes: minutes
    }
  }

  public func values(for component: Component) -> ClosedRange<Int> {
    switch component {
    case .days: 0...7
    case .hours: days == 7 ? 0...0 : 0...23
    case .minutes: days == 7 ? 0...0 : (days == 0 && hours == 0 ? 5...59 : 0...59)
    }
  }

  /// An explicit unit edit keeps the total within bounds: seven days clears the smaller
  /// units, and dropping the last day/hour from a zero-minute duration selects five minutes.
  /// Invalid unit values are rejected before arithmetic, including overflowing integers.
  public func replacing(_ component: Component, with value: Int) -> Self? {
    guard values(for: component).contains(value) else { return nil }
    let day = component == .days ? value : days
    let hour = component == .hours ? value : hours
    let minute = component == .minutes ? value : minutes
    let total = day * 24 * 60 + hour * 60 + minute
    return Self(
      totalMinutes: min(
        max(total, Self.supportedMinutes.lowerBound), Self.supportedMinutes.upperBound))
  }
}
