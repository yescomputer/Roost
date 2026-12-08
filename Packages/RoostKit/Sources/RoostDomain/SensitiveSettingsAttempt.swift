public import Foundation
public import RoostIdentity

public struct SensitiveSettingsAttempt: Sendable, Equatable, Codable {
  public enum Phase: String, Sendable, Codable { case pending, acknowledged, unknown }
  public let formatVersion: Int
  public let id: UUID
  public let owner: AccountRef
  public let desired: Bool
  public var phase: Phase
  public var dispatched: Bool
  public init(owner: AccountRef, desired: Bool) {
    formatVersion = 1
    id = UUID()
    self.owner = owner
    self.desired = desired
    phase = .pending
    dispatched = false
  }
}
public protocol SensitiveSettingsJournaling: Sendable {
  func pending(owner: AccountID) async throws -> SensitiveSettingsAttempt?
  func begin(_ attempt: SensitiveSettingsAttempt) async throws
  func update(_ attempt: SensitiveSettingsAttempt) async throws
  func finish(_ attempt: SensitiveSettingsAttempt) async throws
  func releaseUndispatched(_ attempt: SensitiveSettingsAttempt) async throws
  func canReconcile(_ attempt: SensitiveSettingsAttempt) async -> Bool
}
