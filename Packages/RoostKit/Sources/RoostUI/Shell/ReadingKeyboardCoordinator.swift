import Foundation
import Observation
import RoostDomain
import RoostIdentity
import SwiftUI

/// A retained set of profile sections has one explicit, live keyboard selection.
@MainActor @Observable final class ReadingKeyboardSelection {
  let id = UUID()
  private(set) var owner: AccountRef?
  private(set) var query: QueryIdentity?
  func select(_ query: QueryIdentity, owner: AccountRef) {
    self.owner = owner
    self.query = query
  }
}

struct ReadingKeyboardClaim {
  let page: UUID
  let owner: AccountRef
  let query: QueryIdentity
  let tab: AppTab
  let depth: Int
  let enabled: Bool
  let filterRevision: UInt64
  let revealed: Set<String>
  var selectionID: UUID? = nil
  weak var selection: ReadingKeyboardSelection? = nil
  weak var model: TimelinePageModel?
  weak var scope: ReadingZoomScope?

  var valid: Bool {
    guard enabled, let model, let scope else { return false }
    if let selectionID {
      guard let selection, selection.id == selectionID, selection.owner == owner,
        selection.query == query
      else { return false }
    }
    return scope.valid && scope.id == page && scope.owner == owner
      && model.owns(query: query, account: owner)
  }
  var likePost: PostRowModel? {
    TimelineKeyboardLike.target(
      model?.focusedPost(matchingFilterRevision: filterRevision), owner: owner,
      enabled: valid, revealed: revealed)
  }
}

/// Pages publish weak targets. Only the shell registers hardware keyboard commands.
@MainActor @Observable final class ReadingKeyboardCoordinator {
  private struct Registration {
    let claim: ReadingKeyboardClaim
    let order: UInt64
  }
  private struct RetiredScope {
    weak var scope: ReadingZoomScope?
  }
  private var claims: [UUID: Registration] = [:]
  private var replaced: [UUID: RetiredScope] = [:]
  private var sequence: UInt64 = 0
  let activeOwner: AccountRef
  private var cleared = false
  init(owner: AccountRef) { activeOwner = owner }
  func update(_ claim: ReadingKeyboardClaim) {
    replaced = replaced.filter { $0.value.scope != nil }
    guard replaced[claim.page] == nil else { return }
    guard claim.enabled else {
      retire(claim.page)
      return
    }
    guard !cleared, activeOwner == claim.owner, claim.valid else { return }
    // A replacement at the same path position permanently retires its predecessor.
    let predecessors = claims.filter {
      $0.value.claim.tab == claim.tab && $0.value.claim.depth == claim.depth
        && $0.key != claim.page
    }
    for (page, registration) in predecessors {
      // Only siblings governed by the same live selection can legitimately return. Old
      // pages from another container remain permanently retired at this path position.
      if claim.selectionID == nil || registration.claim.selectionID != claim.selectionID {
        replaced[page] = RetiredScope(scope: registration.claim.scope)
      }
      claims.removeValue(forKey: page)
    }
    sequence += 1
    claims[claim.page] = Registration(claim: claim, order: sequence)
  }
  func retire(_ page: UUID) { claims.removeValue(forKey: page) }
  func clear() {
    claims = [:]
    replaced = [:]
    cleared = true
  }
  func current(owner: AccountRef, tab: AppTab, depth: Int) -> ReadingKeyboardClaim? {
    guard !cleared, activeOwner == owner else { return nil }
    return claims.values.filter {
      $0.claim.owner == owner && $0.claim.tab == tab && $0.claim.depth == depth && $0.claim.valid
    }.max(by: { $0.order < $1.order })?.claim
  }
}

extension EnvironmentValues {
  @Entry var readingKeyboardTab: AppTab? = nil
  @Entry var readingKeyboardDepth = 0
  @Entry var readingKeyboardSelection: ReadingKeyboardSelection? = nil
  /// Set on a tab's stack when its tab is chosen again at the root page.
  @Entry var readingTopRequest: ReadingTopRequest? = nil
}

/// The path position is a one-time destination seed, so pushing another route never changes
/// the ownership depth of an earlier retained page.
struct ReadingKeyboardDestination: ViewModifier {
  @State private var depth: Int
  init(depth: Int) { _depth = State(initialValue: depth) }
  func body(content: Content) -> some View {
    content.environment(\.readingKeyboardDepth, depth)
  }
}
