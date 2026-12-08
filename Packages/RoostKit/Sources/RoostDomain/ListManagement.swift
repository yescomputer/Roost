public import Foundation
public import RoostIdentity

/// Ordinary list fields only; banner editing is outside this feature's request contract.
public struct ListDetails: Sendable, Equatable, Codable {
  public var name: String
  public var description: String
  public var isPrivate: Bool
  public init(name: String, description: String, isPrivate: Bool) {
    self.name = name
    self.description = description
    self.isPrivate = isPrivate
  }
  public func matches(_ list: ListSummary) -> Bool {
    name == list.name && description == (list.description ?? "") && isPrivate == list.isPrivate
  }
  /// The official form exposes 25/100 counters. UTF-16 limits conservatively bound
  /// multi-scalar input; the form's precise Unicode counting has not been observed.
  public var isValid: Bool {
    !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && name.utf16.count <= 25 && name.first?.isNumber != true
      && description.utf16.count <= 100
  }
}

public enum ListManagementError: Error, Sendable, Equatable {
  case unavailable, invalidFields, notOwner, rejected, unconfirmed, uncertainCreation,
    corruptJournal
}

/// An ID from the write answer is retained before the independent read, so a failed read
/// or restart resumes confirmation rather than creating another list.
public struct ListCreationReceipt: Sendable, Equatable, Codable {
  public let operation: UUID
  public let details: ListDetails
  public var listID: String?
  public var confirmed: Bool
  public init(operation: UUID, details: ListDetails, listID: String? = nil, confirmed: Bool = false)
  {
    self.operation = operation
    self.details = details
    self.listID = listID
    self.confirmed = confirmed
  }
}

public struct ListDeletionReceipt: Sendable, Codable, Equatable {
  public let operation: UUID
  public let list: String
  public var acknowledged: Bool
  public var confirmed: Bool
  public init(operation: UUID, list: String, acknowledged: Bool = false, confirmed: Bool = false) {
    self.operation = operation
    self.list = list
    self.acknowledged = acknowledged
    self.confirmed = confirmed
  }
}
/// Implementations check the current owner with a fresh read before any existing-list write.
/// Returning from create/update/delete/member change means a separate server read confirmed it.
public protocol ListManaging: Sendable {
  func read(_ list: String, owner: AccountRef) async throws -> ListSummary
  func create(_ details: ListDetails, owner: AccountRef) async throws -> ListSummary
  func resumeCreation(owner: AccountRef) async throws -> ListSummary?
  /// The user explicitly supplies a stable list identity after a lost create response.
  /// A fresh owner/details match may resolve its receipt, without sending another create.
  func recoverCreation(_ list: String, owner: AccountRef) async throws -> ListSummary
  func update(_ list: String, details: ListDetails, owner: AccountRef) async throws -> ListSummary
  func delete(_ list: String, owner: AccountRef) async throws
  /// Reads an acknowledged deletion's result after restart, without issuing a delete.
  func resumeDeletion(_ list: String, owner: AccountRef) async throws -> Bool
  func setMember(_ desired: Bool, user: UserIdentity, list: String, owner: AccountRef) async throws
    -> ListSummary
}
