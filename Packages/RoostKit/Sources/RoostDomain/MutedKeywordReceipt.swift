public import Foundation
public import RoostIdentity

public struct MutedKeywordIntent: Sendable, Equatable, Codable {
  public let keyword: String
  public let surfaces: [MutedKeywordSurface]
  public let excludeFollowing: Bool
  /// nil preserves an existing word's exact expiration; it is invalid for creation.
  public let duration: MutedKeywordDuration?
  public init(
    keyword: String, surfaces: [MutedKeywordSurface], excludeFollowing: Bool,
    duration: MutedKeywordDuration?
  ) {
    self.keyword = keyword
    self.surfaces = surfaces
    self.excludeFollowing = excludeFollowing
    self.duration = duration
  }
  public func validate() throws {
    guard !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      keyword.count <= 140,
      !keyword.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
      !surfaces.isEmpty, Set(surfaces).count == surfaces.count
    else { throw NotificationFilterError.malformed }
  }
  public var wireSurfaces: [String] { surfaces.map(\.rawValue).sorted() }
  public var wireOptions: [String] { excludeFollowing ? ["exclude_following_accounts"] : [] }
  public func matches(_ keyword: MutedKeyword, previous: MutedKeyword? = nil) -> Bool {
    guard keyword.writable, keyword.keyword == self.keyword,
      keyword.surfaces?.sorted() == wireSurfaces, keyword.options?.sorted() == wireOptions,
      let created = keyword.createdAt
    else { return false }
    guard let duration else {
      return previous?.writable == true && previous?.keyword == self.keyword
        && keyword.validUntil == previous?.validUntil
    }
    if let requested = duration.milliseconds, let actual = keyword.validUntil {
      // The official edit form extends a finite word from its previous expiry. A new word,
      // or a previously permanent word, starts the period at the returned creation time.
      let base = previous?.validUntil ?? created
      let expected = base.addingReportingOverflow(requested)
      guard !expected.overflow else { return false }
      let difference = actual.subtractingReportingOverflow(expected.partialValue)
      return !difference.overflow && (-1000...1000).contains(difference.partialValue)
    }
    return duration == .forever && keyword.validUntil == nil
  }
}
public enum MutedKeywordOperation: String, Sendable, Equatable, Codable {
  case create, update, destroy
}
public struct MutedKeywordReceipt: Sendable, Equatable, Codable {
  public enum Phase: String, Sendable, Equatable, Codable {
    case prepared, dispatched, acknowledged, unknown
  }
  public let id: UUID
  public let owner: AccountID
  public let operation: MutedKeywordOperation
  public let intent: MutedKeywordIntent
  public let oldID: String?
  /// The fresh pre-write object makes expiry matching deterministic after a cold restart.
  public let previous: MutedKeyword?
  public let startedAt: Date
  public var phase: Phase = .prepared
  public var dispatched: Bool = false
  public var dispatchFence: DispatchFence?
  public var recoveryFence: DispatchFence?
  public var acknowledged: MutedKeyword?
  public init(
    id: UUID = UUID(), owner: AccountID, operation: MutedKeywordOperation,
    intent: MutedKeywordIntent, oldID: String?, startedAt: Date = Date(),
    previous: MutedKeyword? = nil
  ) {
    self.id = id
    self.owner = owner
    self.operation = operation
    self.intent = intent
    self.oldID = oldID
    self.previous = previous
    self.startedAt = startedAt
  }
  public var valid: Bool {
    (try? intent.validate()) != nil
      && (operation == .create ? oldID == nil : oldID?.isEmpty == false)
      && (operation != .create || intent.duration != nil)
      && (intent.duration != nil || previous != nil)
      && (previous == nil
        || (operation != .create && previous?.writable == true
          && previous?.id == oldID && previous?.keyword == intent.keyword))
      && (phase == .prepared || dispatched)
      && (dispatchFence == nil || dispatched)
      && (acknowledged == nil || operation != .destroy)
  }
  public func hasIdentityConflict(in keywords: [MutedKeyword], retiredIDs: Set<String> = []) -> Bool
  {
    var retired = retiredIDs
    if operation == .update, let oldID, let acknowledged, oldID != acknowledged.id {
      retired.insert(oldID)
    }
    if keywords.contains(where: { retired.contains($0.id) }) { return true }
    let same = keywords.filter { $0.keyword == intent.keyword }
    return same.count > 1
      || (operation == .update
        && keywords.contains(where: {
          $0.id == oldID && same.contains(where: { $0.id != oldID })
        }))
  }
  public func adoptionCandidate(in keywords: [MutedKeyword], retiredIDs: Set<String> = [])
    -> MutedKeyword?
  {
    guard !hasIdentityConflict(in: keywords, retiredIDs: retiredIDs) else { return nil }
    let same = keywords.filter { $0.keyword == intent.keyword }
    guard same.count == 1, let word = same.first, intent.matches(word, previous: previous) else {
      return nil
    }
    return word
  }
  /// Both adoption actions apply the same identity checks before comparing settings.
  public func currentXCandidate(in keywords: [MutedKeyword], retiredIDs: Set<String> = [])
    -> MutedKeyword?
  {
    guard !hasIdentityConflict(in: keywords, retiredIDs: retiredIDs), operation == .update,
      dispatched, let word = keywords.first(where: { $0.keyword == intent.keyword }),
      word.writable, !intent.matches(word, previous: previous)
    else { return nil }
    return word
  }
}
public nonisolated protocol MutedKeywordJournaling: Sendable {
  func acquire(owner: AccountRef) throws -> UUID
  func release(_ operation: UUID, owner: AccountRef)
  func active(owner: AccountRef) -> Bool
  func pending(owner: AccountRef) throws -> MutedKeywordReceipt?
  func retiredIDs(owner: AccountRef) throws -> Set<String>
  func needsReview(owner: AccountRef) throws -> Bool
  func historySnapshot(owner: AccountRef, after marker: RequestObservation) throws
    -> MutedKeywordHistorySnapshot
  func reconcileHistory(
    _ keywords: [MutedKeyword], observation: RequestObservation,
    snapshot: MutedKeywordHistorySnapshot, owner: AccountRef
  ) throws
  func claim(_ receipt: MutedKeywordReceipt, owner: AccountRef) throws
  func update(_ receipt: MutedKeywordReceipt, owner: AccountRef) throws
  func finish(_ receipt: MutedKeywordReceipt, owner: AccountRef, retiring: Set<String>) throws
}
extension MutedKeywordJournaling {
  public func finish(_ receipt: MutedKeywordReceipt, owner: AccountRef) throws {
    try finish(receipt, owner: owner, retiring: [])
  }
}
