/// A server-held setting as this device knows it. Only `loaded` is a baseline for a change;
/// `unknown` and `failed` never stand in for a default such as false.
public enum RemoteSetting<Value: Sendable & Equatable>: Sendable, Equatable {
  case unknown
  case loaded(Value)
  /// The last read or write could not confirm the server value; it is still unknown.
  case failed

  public var baseline: Value? {
    if case .loaded(let value) = self { return value }
    return nil
  }
}

/// Canonical loading state machine for asynchronous UI data loads.
public enum Loadable<Value: Sendable>: Sendable {
  case idle
  case loading(previous: Value? = nil)
  case loaded(Value)
  case failed(previous: Value? = nil)

  public var value: Value? {
    switch self {
    case .idle: nil
    case .loading(let previous), .failed(let previous): previous
    case .loaded(let value): value
    }
  }

  public var isLoading: Bool {
    if case .loading = self { return true }
    return false
  }

  public var isFailed: Bool {
    if case .failed = self { return true }
    return false
  }
}

extension Loadable: Equatable where Value: Equatable {}
