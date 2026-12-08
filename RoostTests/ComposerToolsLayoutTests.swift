import Observation
import RoostDomain
import RoostIdentity
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

@MainActor @Observable private final class MeasuredSizes {
  var sizes: [String: CGSize] = [:]
}

extension View {
  fileprivate func measured(_ key: String, in store: MeasuredSizes) -> some View {
    onGeometryChange(for: CGSize.self, of: { $0.size }, action: { store.sizes[key] = $0 })
  }
}

/// The editors' bottom tools at the largest text size: no label wraps inside a word, is cut
/// short or squeezed, and the bar that replaces the tools while a post waits stays on screen.
@Suite(.serialized) @MainActor struct ComposerToolsLayoutTests {
  private func host<Content: View>(_ content: Content, width: CGFloat, height: CGFloat)
    throws -> (UIWindow, UIWindow?)
  {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(
      rootView: content.frame(width: width, height: height)
        .environment(\.locale, Locale(identifier: "en_US")))
    window.makeKeyAndVisible()
    return (window, previous)
  }

  /// The post editor's tools at an accessibility size, as narrow as an iPhone gets and as wide
  /// as the largest one: one insert menu, a three-digit or an over-limit count, and Drafts.
  @Test(arguments: [320.0, 440.0], [249, -1234])
  func countAndDraftsStayOnOneLineAtTheLargestSize(_ width: Double, _ remaining: Int)
    async throws
  {
    let store = MeasuredSizes()
    let row = VStack(spacing: 0) {
      Spacer()
      HStack(spacing: 12) {
        Image(systemName: "plus.circle").frame(minWidth: 44, minHeight: 44)
          .measured("add", in: store)
        Spacer(minLength: 0)
        ComposerRemainingCount(remaining: remaining, identifier: "count").inEditorTools()
          .measured("count", in: store)
        Text("Drafts").composerToolLabel().measured("drafts", in: store)
      }
      .composerToolCapsule(identifier: "composer-insert-tools")
      .measured("capsule", in: store)
      // One-line references in the capped size the capsule uses.
      VStack {
        ComposerRemainingCount(remaining: remaining, identifier: "line").fixedSize()
          .measured("count-line", in: store)
        Text("Drafts").fixedSize().measured("drafts-line", in: store)
      }
      .dynamicTypeSize(.accessibility1).hidden().frame(height: 0)
    }
    .dynamicTypeSize(.accessibility5)
    let (window, previous) = try host(row, width: width, height: 600)
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await waitForNativeFrame { store.sizes.count == 6 }
    let sizes = store.sizes
    let count = try #require(sizes["count"])
    let countLine = try #require(sizes["count-line"])
    #expect(count.height <= countLine.height + 0.5, "Count wrapped: \(count) vs \(countLine)")
    #expect(count.width >= countLine.width - 0.5, "Count squeezed: \(count) vs \(countLine)")
    let drafts = try #require(sizes["drafts"])
    let draftsLine = try #require(sizes["drafts-line"])
    #expect(drafts.height <= max(44, draftsLine.height + 0.5), "Drafts wrapped: \(drafts)")
    #expect(drafts.width >= draftsLine.width - 0.5, "Drafts squeezed: \(drafts)")
    #expect(drafts.width >= 44 && drafts.height >= 44)
    let add = try #require(sizes["add"])
    #expect(add.width >= 44 && add.height >= 44)
    // Everything sits inside the capsule, which fits the width.
    let capsule = try #require(sizes["capsule"])
    #expect(capsule.width <= width + 0.5)
    #expect(capsule.height < 80)
  }

  @Test func sendDelayBarStopsGrowingAtTheToolsSizeAndKeepsItsButtonsOnScreen() async throws {
    let owner = AccountRef(id: AccountID(userID: "send-delay-layout"), sessionGeneration: 1)
    let controller = SendDelayController(
      owner: owner, sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
    controller.setActive(true)
    controller.start(
      owner: owner, delay: .thirty, prepare: { true }, valid: { true }, send: {})
    defer { controller.cancel() }
    try await waitForNativeFrame { controller.isWaiting }
    let store = MeasuredSizes()
    func bar(_ size: DynamicTypeSize, _ key: String) -> some View {
      SendDelayControls(controller: controller).composerSendDelayBar()
        .dynamicTypeSize(size).measured(key, in: store)
    }
    // The narrowest phone, and portrait and landscape widths of the largest one.
    for (width, suffix) in [(320.0, "narrow"), (440.0, "portrait"), (956.0, "landscape")] {
      let page = VStack(spacing: 0) {
        Spacer(minLength: 0)
        bar(.accessibility5, "largest-" + suffix)
        bar(.accessibility1, "capped-" + suffix)
      }
      let (window, previous) = try host(page, width: width, height: 900)
      defer {
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKey()
      }
      try await waitForNativeFrame {
        store.sizes["largest-" + suffix] != nil && store.sizes["capped-" + suffix] != nil
      }
    }
    for suffix in ["narrow", "portrait", "landscape"] {
      let largest = try #require(store.sizes["largest-" + suffix])
      let capped = try #require(store.sizes["capped-" + suffix])
      #expect(abs(largest.height - capped.height) < 0.5, "\(suffix): \(largest) vs \(capped)")
    }
    // Landscape leaves the editor most of its short height.
    let landscape = try #require(store.sizes["largest-landscape"])
    #expect(landscape.height <= 440 / 2)
  }
}
