import Foundation

public enum ExploreTarget: Sendable, Hashable, Codable {
  case search(String)
  case story(String)

  public static func isValidIdentifier(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 4096
      && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
  }

  public static func parse(_ text: String?) -> Self? {
    guard let text, text.utf8.count <= 16_384, var url = URLComponents(string: text),
      url.user == nil, url.password == nil, url.port == nil, url.fragment == nil
    else { return nil }
    // X writes a space in these queries as "+", which `URLComponents` keeps; a real plus sign
    // arrives as %2B.
    url.percentEncodedQuery = url.percentEncodedQuery?.replacing("+", with: "%20")
    let native = url.scheme == "twitter"
    guard native || (url.scheme == "https" && ["x.com", "twitter.com"].contains(url.host))
    else { return nil }
    if (native && url.host == "search" && ["", "/"].contains(url.path))
      || (!native && url.path == "/search")
    {
      let values = (url.queryItems ?? []).filter { $0.name == (native ? "query" : "q") }
      guard values.count == 1, let query = values.first?.value, !query.isEmpty,
        !query.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      else { return nil }
      return .search(query)
    }
    let components = url.path.split(separator: "/", omittingEmptySubsequences: true)
    let id: String?
    if native, url.host == "trending", components.count == 1 {
      id = components.first.map(String.init)
    } else if !native, components.count == 3, components[0] == "i", components[1] == "trending" {
      id = components.last.map(String.init)
    } else {
      id = nil
    }
    guard url.query == nil, let id, isValidIdentifier(id) else { return nil }
    return .story(id)
  }
}

public struct ExploreSegment: Sendable, Equatable, Codable, Identifiable {
  public let id: String
  public let label: String
  public let timelineID: String
  public let refreshInterval: Int?
  public init(id: String, label: String, timelineID: String, refreshInterval: Int? = nil) {
    self.id = id
    self.label = label
    self.timelineID = timelineID
    self.refreshInterval = refreshInterval
  }
}

public struct ExploreOverview: Sendable, Equatable, Codable {
  public let initialID: String
  public let segments: [ExploreSegment]
  public init(initialID: String, segments: [ExploreSegment]) {
    self.initialID = initialID
    self.segments = segments
  }
}

public struct ExploreStory: Sendable, Equatable, Codable {
  public let id: String
  public let title: String?
  public let topics: [String]
  public let summary: String?
  public let disclaimer: String?
  public let timelines: [ExploreSegment]
  public init(
    id: String, title: String?, topics: [String], summary: String?, disclaimer: String?,
    timelines: [ExploreSegment]
  ) {
    self.id = id
    self.title = title
    self.topics = topics
    self.summary = summary
    self.disclaimer = disclaimer
    self.timelines = timelines
  }
}

public struct ExploreTrend: Sendable, Equatable, Codable {
  public let name: String
  public let context: String?
  public let postCount: String?
  public let target: ExploreTarget?
  /// Ephemeral menu material is deliberately absent from cached pages.
  public var feedback: TrendFeedbackMenu? = nil
  private enum CodingKeys: String, CodingKey { case name, context, postCount, target }

  public init(
    name: String, context: String?, postCount: String?, target: ExploreTarget?,
    feedback: TrendFeedbackMenu? = nil
  ) {
    self.name = name
    self.context = context
    self.postCount = postCount
    self.target = target
    self.feedback = feedback
  }

  public var identity: Identity { Identity(name: name, target: target) }
  public struct Identity: Sendable, Hashable {
    public let name: String
    public let target: ExploreTarget?
    public init(name: String, target: ExploreTarget?) {
      self.name = name
      self.target = target
    }
  }
}
