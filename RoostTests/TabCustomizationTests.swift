import Foundation
import SwiftUI
import Testing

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
    if #available(iOS 18.4, *) { layout[tab: "roost.search"].sidebarVisibility = .hidden }
    let stored = AppStorage(wrappedValue: TabViewCustomization(), Self.primaryKey, store: defaults)
    stored.wrappedValue = layout
    let reopened = AppStorage(
      wrappedValue: TabViewCustomization(), Self.primaryKey, store: defaults)
    let other = AppStorage(wrappedValue: TabViewCustomization(), Self.secondaryKey, store: defaults)
    #expect(reopened.wrappedValue == layout)
    if #available(iOS 18.4, *) {
      #expect(reopened.wrappedValue[tab: "roost.search"].sidebarVisibility == .hidden)
      #expect(other.wrappedValue[tab: "roost.search"].sidebarVisibility != .hidden)
    }
    #expect(defaults.object(forKey: Self.secondaryKey) == nil)
  }
}
