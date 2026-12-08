public import Foundation
public import RoostIdentity

public enum ProfileEditingError: Error, Sendable, Equatable {
  case unavailable, invalidFields, changed, uncertain, corruptJournal
}

public enum ProfileEditValidation {
  /// The web form exposes 50 / 160 / 30 / 100. UTF-16 is a conservative local budget; this
  /// does not claim that X counts composed emoji in the same units.
  public static func valid(_ fields: OwnProfileFields) -> Bool {
    guard !fields.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      fields.name.utf16.count <= 50, fields.bio.utf16.count <= 160,
      fields.location.utf16.count <= 30, fields.website.utf16.count <= 100,
      ![fields.name, fields.bio, fields.location, fields.website].contains(where: {
        $0.unicodeScalars.contains { $0.value < 32 && $0 != "\n" }
      }), !fields.name.contains("\n"), !fields.location.contains("\n")
    else { return false }
    if fields.website.isEmpty { return true }
    guard !fields.website.contains(where: { $0.isWhitespace }),
      let url = URL(string: fields.website), let scheme = url.scheme?.lowercased(),
      ["https", "http"].contains(scheme),
      url.host()?.isEmpty == false, url.user == nil, url.password == nil
    else { return false }
    return true
  }
}

public struct ProfileEditReceipt: Sendable, Codable, Equatable {
  public let operation: UUID
  public let fields: OwnProfileFields
  public let action: ProfileEditAction
  public init(operation: UUID = UUID(), fields: OwnProfileFields, action: ProfileEditAction = .text)
  {
    self.operation = operation
    self.fields = fields
    self.action = action
  }
}

public protocol OwnProfileEditing: Sendable {
  var imagesAvailable: Bool { get }
  var bannerAvailable: Bool { get }
  var removeBannerAvailable: Bool { get }
  func read(username: String, owner: AccountRef) async throws -> OwnProfileSnapshot
  func pending(owner: AccountRef) async throws -> ProfileEditReceipt?
  func save(_ fields: OwnProfileFields, baseline: OwnProfileSnapshot) async throws
    -> ProfileEditResult
  /// A fresh read followed by the user's explicit choice to use current values. Never resends.
  func useCurrent(username: String, owner: AccountRef) async throws -> OwnProfileSnapshot
  func saveImage(_ change: ProfileImageChange, baseline: OwnProfileSnapshot) async throws
    -> ProfileEditResult
}

public enum ProfileEditAction: String, Codable, Sendable {
  case text, avatar, banner, removeBanner
}
public enum ProfileImageSlot: String, Codable, Sendable { case avatar, banner }
public enum ProfileImageChange: Sendable {
  case photo(slot: ProfileImageSlot, file: URL)
  case removeBanner
  public var action: ProfileEditAction {
    switch self {
    case .photo(let slot, _): slot == .avatar ? .avatar : .banner
    case .removeBanner: .removeBanner
    }
  }
}
extension OwnProfileEditing {
  public var imagesAvailable: Bool { false }
  public var bannerAvailable: Bool { false }
  public var removeBannerAvailable: Bool { false }
  public func saveImage(_ change: ProfileImageChange, baseline: OwnProfileSnapshot) async throws
    -> ProfileEditResult
  { throw ProfileEditingError.unavailable }
}

public struct ProfileEditResult: Sendable {
  public let snapshot: OwnProfileSnapshot
  public let cacheSaved: Bool
  public init(snapshot: OwnProfileSnapshot, cacheSaved: Bool) {
    self.snapshot = snapshot
    self.cacheSaved = cacheSaved
  }
}
