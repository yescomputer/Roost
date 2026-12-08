public import RoostIdentity

public enum ExploreError: Error, Sendable, Equatable {
  case malformed, incomplete, conflict, unavailable, staleTarget, pending
}

/// All six values travel together. A missing value is never a server default.
public struct ExploreSettings: Sendable, Equatable, Codable {
  public let isStoriesAvailable: Bool
  public let isUnifiedTrends: Bool
  public let places: [JSONValue]
  public let useCurrentLocation: Bool
  public let useFunModeStories: Bool
  public let usePersonalizedTrends: Bool

  public init(
    isStoriesAvailable: Bool,
    isUnifiedTrends: Bool,
    places: [JSONValue],
    useCurrentLocation: Bool,
    useFunModeStories: Bool,
    usePersonalizedTrends: Bool
  ) {
    self.isStoriesAvailable = isStoriesAvailable
    self.isUnifiedTrends = isUnifiedTrends
    self.places = places
    self.useCurrentLocation = useCurrentLocation
    self.useFunModeStories = useFunModeStories
    self.usePersonalizedTrends = usePersonalizedTrends
  }

  public func changing(
    places: [JSONValue]? = nil,
    useCurrentLocation: Bool? = nil,
    usePersonalizedTrends: Bool? = nil
  ) -> Self {
    Self(
      isStoriesAvailable: isStoriesAvailable,
      isUnifiedTrends: isUnifiedTrends,
      places: places ?? self.places,
      useCurrentLocation: useCurrentLocation ?? self.useCurrentLocation,
      useFunModeStories: useFunModeStories,
      usePersonalizedTrends: usePersonalizedTrends ?? self.usePersonalizedTrends)
  }
}
