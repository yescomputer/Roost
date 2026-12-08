import Foundation
import Observation
import RoostDomain
import RoostIdentity
import SwiftUI

/// Badge attention follows existing reads and actual visible notification rows; no prefetch or
/// remote mark-read request is introduced. Late passive cache results cannot replace a live read.
@MainActor @Observable
final class NotificationAttention {
  let owner: AccountRef
  private(set) var unread: Set<String> = []
  private struct Attention {
    let fetchedAt: Date
    let unread: Set<String>
  }
  private var tabs: [NotificationTab: Attention] = [:]
  init(owner: AccountRef) { self.owner = owner }
  func update(_ state: TimelineState?, owner: AccountRef) {
    guard self.owner == owner, let state, state.query.account == owner.id,
      let tab = NotificationTab(query: state.query)
    else { return }
    guard let date = state.fetchedAt, tabs[tab].map({ date >= $0.fetchedAt }) ?? true else {
      return
    }
    let ids = Set(state.unreadEntries.filter { $0.value }.keys)
    tabs[tab] = Attention(fetchedAt: date, unread: ids)
    if tab == .all { unread = ids }
  }
  func hasNew(owner: AccountRef, preferences: PreferencesModel, tab: NotificationTab = .all) -> Bool
  {
    guard self.owner == owner, preferences.account == owner else { return false }
    return !(tabs[tab]?.unread ?? []).subtracting(preferences.notificationViews(for: tab).ids)
      .isEmpty
  }
}
