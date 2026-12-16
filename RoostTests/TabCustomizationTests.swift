import Foundation
import RoostDomain
import RoostPersistence
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

@Suite(.serialized) @MainActor struct TabCustomizationTests {
  private static let suiteName = "yes.computer.roost.tests.tab-customization"
  private static let primaryKey = "tab-customization-namespace-a"
  private static let secondaryKey = "tab-customization-namespace-b"

  @Test func sidebarCustomizationPersistsAndNamespacesStayIndependent() throws {
    let defaults = try #require(UserDefaults(suiteName: Self.suiteName))
    defaults.removeObject(forKey: Self.primaryKey)
    defaults.removeObject(forKey: Self.secondaryKey)
    defer {
      defaults.removeObject(forKey: Self.primaryKey)
      defaults.removeObject(forKey: Self.secondaryKey)
    }
    var layout = TabViewCustomization()
    layout[tab: "roost.search"].sidebarVisibility = .hidden
    let stored = AppStorage(wrappedValue: TabViewCustomization(), Self.primaryKey, store: defaults)
    stored.wrappedValue = layout
    let reopened = AppStorage(
      wrappedValue: TabViewCustomization(), Self.primaryKey, store: defaults)
    let other = AppStorage(wrappedValue: TabViewCustomization(), Self.secondaryKey, store: defaults)
    #expect(reopened.wrappedValue == layout)
    #expect(reopened.wrappedValue[tab: "roost.search"].sidebarVisibility == .hidden)
    #expect(other.wrappedValue[tab: "roost.search"].sidebarVisibility != .hidden)
    #expect(defaults.object(forKey: Self.secondaryKey) == nil)
  }

  private func findCollectionView(in view: UIView) -> UICollectionView? {
    if let cv = view as? UICollectionView { return cv }
    for sub in view.subviews {
      if let found = findCollectionView(in: sub) { return found }
    }
    return nil
  }

  private func describeSection0Cells(_ cv: UICollectionView) -> [String] {
    guard cv.numberOfSections > 0 else { return [] }
    return (0..<cv.numberOfItems(inSection: 0)).map { item in
      let ip = IndexPath(item: item, section: 0)
      guard let cell = cv.cellForItem(at: ip) else { return "\(item):nil" }
      if let listCell = cell as? UICollectionViewListCell {
        let acc = listCell.accessories.map { String(describing: $0) }
        return "\(item):editing=\(listCell.configurationState.isEditing),acc=\(acc)"
      }
      return "\(item):\(type(of: cell))"
    }
  }

  private func cellControlState(_ cell: UICollectionViewListCell) -> (
    editing: Bool, delete: Bool, reorder: Bool
  ) {
    let descriptions = cell.accessories.map { String(describing: $0) }
    let hasDelete = descriptions.contains { $0.localizedCaseInsensitiveContains("delete") }
    let hasReorder = descriptions.contains { $0.localizedCaseInsensitiveContains("reorder") }
    return (cell.configurationState.isEditing, hasDelete, hasReorder)
  }

  private func assertSection0Controls(
    _ cv: UICollectionView,
    expectedCount: Int,
    expectDelete: Bool,
    step: String
  ) async throws {
    try await waitForNativeFrame {
      guard cv.numberOfSections > 0, cv.numberOfItems(inSection: 0) == expectedCount else {
        return false
      }
      for item in 0..<expectedCount {
        guard
          let cell = cv.cellForItem(at: IndexPath(item: item, section: 0))
            as? UICollectionViewListCell
        else { return false }
        let state = self.cellControlState(cell)
        if !(state.editing && state.reorder && state.delete == expectDelete) { return false }
      }
      return true
    }
    let snapshot = describeSection0Cells(cv)
    for item in 0..<expectedCount {
      let cell = try #require(
        cv.cellForItem(at: IndexPath(item: item, section: 0)) as? UICollectionViewListCell,
        "\(step): missing cell \(item); snapshot=\(snapshot)")
      let state = cellControlState(cell)
      #expect(
        state.editing && state.reorder && state.delete == expectDelete,
        "\(step): row \(item) expected editing=true delete=\(expectDelete) reorder=true; snapshot=\(snapshot)"
      )
    }
  }

  @Test func addedAndRestoredTabBarRowsReceiveEditAndReorderControls() async throws {
    let persistence = try await PersistenceActor.open(inMemory: true)
    let preferences = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await preferences.loadDevice()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: NavigationStack {
        TabBarSettingsView(preferences: preferences, canReadOwnLikes: true, canUseChat: true)
      })
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      guard let cv = self.findCollectionView(in: window) else { return false }
      return cv.numberOfSections > 0 && cv.numberOfItems(inSection: 0) == 4
    }
    let cv = try #require(findCollectionView(in: window))
    try await assertSection0Controls(cv, expectedCount: 4, expectDelete: true, step: "initial 4")

    // 1. Add 5th tab (.history): newly inserted row gets editing, delete, and reorder controls.
    let offsetBeforeAdd = cv.contentOffset.y
    let withHistory = try #require(preferences.tabBarConfiguration.adding(.history))
    preferences.setTabBarConfiguration(withHistory)
    try await assertSection0Controls(
      cv, expectedCount: 5, expectDelete: true, step: "after add 5th")
    #expect(abs(cv.contentOffset.y - offsetBeforeAdd) < 2)

    // 2. Remove down to 2 tabs: canRemove becomes false, delete controls hide while reorder
    // remains active.
    var reduced = withHistory
    for tab in [AppTab.history, .bookmarks, .notifications] {
      reduced = try #require(reduced.removing(tab))
    }
    #expect(reduced.tabs.count == 2 && !reduced.canRemove)
    preferences.setTabBarConfiguration(reduced)
    try await assertSection0Controls(
      cv, expectedCount: 2, expectDelete: false, step: "reduced to 2")

    // 3. Add 3rd tab (2 -> 3): canRemove flips false -> true; all 3 rows get delete & reorder.
    let backToThree = try #require(reduced.adding(.bookmarks))
    preferences.setTabBarConfiguration(backToThree)
    try await assertSection0Controls(
      cv, expectedCount: 3, expectDelete: true, step: "added 3rd from 2")

    // 4. Reorder keeps all controls intact.
    let reordered = try #require(backToThree.moving(fromOffsets: IndexSet(integer: 2), toOffset: 0))
    preferences.setTabBarConfiguration(reordered)
    try await assertSection0Controls(cv, expectedCount: 3, expectDelete: true, step: "reordered")

    // 5. Reset to default tabs restores all 4 rows with editing, delete, and reorder controls.
    preferences.setTabBarConfiguration(.defaultValue)
    try await assertSection0Controls(
      cv, expectedCount: 4, expectDelete: true, step: "reset to default")
  }
}
