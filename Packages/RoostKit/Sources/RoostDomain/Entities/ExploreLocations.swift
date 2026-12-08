public import Foundation
public import RoostIdentity

public struct ExploreLocation: Sendable, Equatable, Codable, Identifiable {
  public let id: String
  public let name: String
  public let type: String
  public init(id: String, name: String, type: String) {
    self.id = id
    self.name = name
    self.type = type
  }
}

/// A selection is tied to one completed autocomplete request, including its owner and prefix.
public struct ExploreLocationSelection: Sendable, Equatable, Identifiable {
  public let id: UUID
  public let owner: AccountRef
  public let prefix: String
  public let choices: [ExploreLocation]
  public init(id: UUID = UUID(), owner: AccountRef, prefix: String, choices: [ExploreLocation]) {
    self.id = id
    self.owner = owner
    self.prefix = prefix
    self.choices = choices
  }
}
