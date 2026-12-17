public import Foundation
public import RoostIdentity
import RoostLinks
import RoostText

public enum AudioSpaceLifecycle: String, Sendable, Equatable, Codable {
  case live
  case replayAvailable
  case ended
  case scheduled
  case unavailable
}

public struct AudioSpaceSpeaker: Sendable, Equatable, Codable, Identifiable {
  public enum Role: String, Sendable, Equatable, Codable {
    case host
    case speaker
  }
  public let id: UserIdentity
  public let name: String
  public let username: String?
  public let avatar: URL?
  public let role: Role
  public init(
    id: UserIdentity, name: String, username: String? = nil, avatar: URL? = nil, role: Role
  ) {
    self.id = id
    self.name = name
    self.username = username
    self.avatar = avatar
    self.role = role
  }
}

public struct AudioSpaceSummary: Sendable, Equatable, Codable, Identifiable {
  public let id: String
  public let title: String
  public let state: AudioSpaceLifecycle
  public let startedAt: Date?
  public let scheduledStart: Date?
  public let listenerCount: Int?
  public let speakers: [AudioSpaceSpeaker]
  public let streamURL: URL?
  public let replaySeekable: Bool

  public init(
    id: String, title: String, state: AudioSpaceLifecycle, startedAt: Date? = nil,
    scheduledStart: Date? = nil, listenerCount: Int? = nil,
    speakers: [AudioSpaceSpeaker] = [], streamURL: URL? = nil, replaySeekable: Bool = false
  ) {
    self.id = id
    self.title = title
    self.state = state
    self.startedAt = startedAt
    self.scheduledStart = scheduledStart
    self.listenerCount = listenerCount
    self.speakers = speakers
    self.streamURL = streamURL
    self.replaySeekable = replaySeekable
  }
}

public struct LiveBroadcastSummary: Sendable, Equatable, Codable, Identifiable {
  public let id: String
  public let title: String
  public let broadcasterName: String?
  public let broadcasterUsername: String?
  public let isLive: Bool
  public let replayAvailable: Bool
  public let viewerCount: Int?
  public let thumbnailURL: URL?
  public let streamURL: URL?

  public init(
    id: String, title: String, broadcasterName: String? = nil,
    broadcasterUsername: String? = nil, isLive: Bool, replayAvailable: Bool,
    viewerCount: Int? = nil, thumbnailURL: URL? = nil, streamURL: URL? = nil
  ) {
    self.id = id
    self.title = title
    self.broadcasterName = broadcasterName
    self.broadcasterUsername = broadcasterUsername
    self.isLive = isLive
    self.replayAvailable = replayAvailable
    self.viewerCount = viewerCount
    self.thumbnailURL = thumbnailURL
    self.streamURL = streamURL
  }
}

public enum AudioStreamSourceError: Error, Sendable, Equatable {
  case unavailable
  case unauthorized
  case invalidStreamURL
}

public protocol AudioSpaceServing: Sendable {
  func space(_ id: String, owner: AccountRef) async throws -> AudioSpaceSummary
  func broadcast(_ id: String, owner: AccountRef) async throws -> LiveBroadcastSummary
}

/// Validates account session ownership and HTTPS stream URLs for Spaces and Broadcasts.
public actor AudioStreamCoordinator {
  private let source: (any AudioSpaceServing)?
  private var generations: [AccountID: UInt64] = [:]

  public init(source: (any AudioSpaceServing)?) {
    self.source = source
  }

  public nonisolated var isAvailable: Bool { source != nil }

  public func synchronizeAccount(_ account: AccountRef) {
    guard account.sessionGeneration >= (generations[account.id] ?? 0) else { return }
    generations[account.id] = account.sessionGeneration
  }

  public func retainAccounts(_ known: Set<AccountID>) {
    generations = generations.filter { known.contains($0.key) }
  }

  public func loadSpace(_ id: String, owner: AccountRef) async throws -> AudioSpaceSummary {
    guard let source else { throw AudioStreamSourceError.unavailable }
    try validateOwner(owner)
    let summary = try await source.space(id, owner: owner)
    try validateOwner(owner)
    try validateStream(summary.streamURL)
    return summary
  }

  public func loadBroadcast(_ id: String, owner: AccountRef) async throws -> LiveBroadcastSummary {
    guard let source else { throw AudioStreamSourceError.unavailable }
    try validateOwner(owner)
    let summary = try await source.broadcast(id, owner: owner)
    try validateOwner(owner)
    try validateStream(summary.streamURL)
    return summary
  }

  private func validateOwner(_ owner: AccountRef) throws {
    if let known = generations[owner.id], owner.sessionGeneration < known {
      throw OwnershipError.superseded
    }
    generations[owner.id] = max(generations[owner.id] ?? 0, owner.sessionGeneration)
    if generations[owner.id] != owner.sessionGeneration {
      throw OwnershipError.superseded
    }
  }

  private func validateStream(_ url: URL?) throws {
    guard let url else { return }
    guard SafeTextURL.parse(url.absoluteString) == url,
      url.scheme?.lowercased() == "https",
      url.user == nil, url.password == nil
    else {
      throw AudioStreamSourceError.invalidStreamURL
    }
  }
}
