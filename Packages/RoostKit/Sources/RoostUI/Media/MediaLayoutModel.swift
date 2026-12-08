public import CoreGraphics
import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity
import SwiftUI

/// Main-actor projection of `MediaLayoutLockStoring` so timeline rows and cards without wire
/// dimensions lock to their verified decoded pixel aspect ratio across reloads and scroll passes.
///
/// Each read observes only its own key's slot, so recording one image's size redraws the views
/// showing that image, not every row. Resource digests are computed once per key.
@MainActor @Observable
public final class MediaLayoutModel {
  @MainActor @Observable final class Slot {
    var ratio: Double?
    init(_ ratio: Double?) { self.ratio = ratio }
  }
  private static let publicScopeKey = "public"
  private static let digestMemoLimit = 4_096
  @ObservationIgnored private let store: any MediaLayoutLockStoring
  /// Scope → resource digest → ratio; the unobserved backing store.
  @ObservationIgnored private var ratiosByScope: [String: [String: Double]] = [:]
  /// Scope → resource digest → slot, created on first read.
  @ObservationIgnored private var slots: [String: [String: Slot]] = [:]
  @ObservationIgnored private var digests: [String: String] = [:]
  @ObservationIgnored private var generations: [AccountID: UInt64] = [:]

  public init(store: any MediaLayoutLockStoring) {
    self.store = store
  }

  public func synchronize(_ owners: Set<AccountRef>) {
    let activeIDs = Set(owners.map(\.id))
    for owner in owners {
      generations[owner.id] = max(generations[owner.id] ?? 0, owner.sessionGeneration)
    }
    generations = generations.filter { activeIDs.contains($0.key) }
    let allowedScopes = Set(activeIDs.map(\.storageKey)).union([Self.publicScopeKey])
    for scope in Set(ratiosByScope.keys).union(slots.keys) where !allowedScopes.contains(scope) {
      clear(scope: scope)
      slots.removeValue(forKey: scope)
    }
  }

  public func warm(account: AccountID?) async {
    let loaded = await store.snapshot(account: account)
    let scope = scopeKey(account)
    let current = ratiosByScope[scope] ?? [:]
    // Values recorded in this process win over the snapshot read from disk.
    for (digest, ratio) in loaded where current[digest] == nil {
      set(ratio, scope: scope, digest: digest)
    }
  }

  public func aspectRatio(for resourceKey: String, account: AccountID?) -> CGFloat? {
    guard !resourceKey.isEmpty else { return nil }
    let scope = scopeKey(account)
    let digest = digest(for: resourceKey)
    let slot: Slot
    if let existing = slots[scope]?[digest] {
      slot = existing
    } else {
      slot = Slot(ratiosByScope[scope]?[digest])
      slots[scope, default: [:]][digest] = slot
    }
    guard let ratio = slot.ratio, ratio.isFinite, ratio > 0 else { return nil }
    return CGFloat(ratio)
  }

  public func record(width: Int, height: Int, for resourceKey: String, owner: AccountRef?) {
    guard !resourceKey.isEmpty, (1...65_535).contains(width), (1...65_535).contains(height) else {
      return
    }
    if let owner {
      if let known = generations[owner.id], owner.sessionGeneration < known {
        return
      }
      generations[owner.id] = max(generations[owner.id] ?? 0, owner.sessionGeneration)
    }
    let ratio = Double(width) / Double(height)
    let scope = scopeKey(owner?.id)
    let digest = digest(for: resourceKey)
    if let current = ratiosByScope[scope]?[digest], abs(current - ratio) < 0.000_1 {
      return
    }
    set(ratio, scope: scope, digest: digest)
    let store = self.store
    Task {
      _ = try? await store.record(width: width, height: height, for: resourceKey, owner: owner)
    }
  }

  public func clearMemory(account: AccountID? = nil) {
    if let account {
      clear(scope: scopeKey(account))
    } else {
      for scope in Set(ratiosByScope.keys).union(slots.keys) { clear(scope: scope) }
    }
  }

  private func set(_ ratio: Double, scope: String, digest: String) {
    ratiosByScope[scope, default: [:]][digest] = ratio
    if let slot = slots[scope]?[digest], slot.ratio != ratio { slot.ratio = ratio }
  }

  /// Slots stay in place, so views observing them see later values recorded for their key.
  private func clear(scope: String) {
    ratiosByScope.removeValue(forKey: scope)
    for slot in (slots[scope] ?? [:]).values where slot.ratio != nil { slot.ratio = nil }
  }

  private func digest(for resourceKey: String) -> String {
    if let known = digests[resourceKey] { return known }
    if digests.count >= Self.digestMemoLimit { digests.removeAll(keepingCapacity: true) }
    let digest = MediaLayoutKey.digest(for: resourceKey)
    digests[resourceKey] = digest
    return digest
  }

  private func scopeKey(_ account: AccountID?) -> String {
    account?.storageKey ?? Self.publicScopeKey
  }
}
