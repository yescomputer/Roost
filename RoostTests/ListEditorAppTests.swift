#if os(iOS)
  import Foundation
  import RoostApplication
  import RoostDomain
  import RoostIdentity
  import RoostPersistence
  import SwiftUI
  import Testing
  import UIKit

  @testable import RoostUI

  private struct UnusedEditorSource: TimelineDataSource {
    func fetch(_ ticket: TimelineLoadTicket) throws -> TimelineReadDelivery {
      throw TimelineReadError.unconfigured
    }
    func validate(_ lease: RequestLease) {}
  }

  @Suite(.serialized) @MainActor struct ListEditorAppTests {
    private func textFields(in view: UIView) -> [UITextField] {
      ((view as? UITextField).map { [$0] } ?? [])
        + view.subviews.flatMap { textFields(in: $0) }
    }

    private func collectionViews(in view: UIView) -> [UICollectionView] {
      ((view as? UICollectionView).map { [$0] } ?? [])
        + view.subviews.flatMap { collectionViews(in: $0) }
    }

    private func findNavigationController(
      in controller: UIViewController
    ) -> UINavigationController? {
      if let nav = controller as? UINavigationController { return nav }
      for child in controller.children {
        if let found = findNavigationController(in: child) { return found }
      }
      return nil
    }

    private func trailingBarItems(in navItem: UINavigationItem) -> [UIBarButtonItem] {
      (navItem.rightBarButtonItems ?? [])
        + navItem.trailingItemGroups.flatMap(\.barButtonItems)
    }

    private func renderEditorContentHeight(
      summary: ListSummary,
      owner: AccountRef,
      manager: ListManagementModel,
      scene: UIWindowScene
    ) async throws -> (height: CGFloat, saveEnabled: Bool?) {
      let previous = scene.keyWindow
      let window = UIWindow(windowScene: scene)
      let host = UIHostingController(
        rootView: ListEditorView(
          owner: owner, list: summary, manager: manager, completed: { _ in }
        )
        .environment(\.locale, Locale(identifier: "en_US"))
        .environment(\.dynamicTypeSize, .accessibility5))
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKey()
      }

      try await waitForNativeFrame {
        !self.collectionViews(in: window).isEmpty && !self.textFields(in: window).isEmpty
      }
      for _ in 0..<4 { try await nextNativeFrame() }
      let cv = try #require(collectionViews(in: window).first)
      cv.layoutIfNeeded()
      let navItem = findNavigationController(in: host)?.topViewController?.navigationItem
      let saveEnabled = navItem.flatMap { trailingBarItems(in: $0).first?.isEnabled }
      return (cv.contentSize.height, saveEnabled)
    }

    @Test func overLimitNameAndLeadingDigitRenderWithoutTruncationAtLargestTextSize() async throws {
      let owner = AccountRef(id: AccountID(userID: "editor-user"), sessionGeneration: 1)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let reader = TimelineReader(
        store: TimelineStore(), cache: try TimelineFileCache(root: root),
        source: UnusedEditorSource())
      let manager = ListManagementModel(manager: nil, reader: reader, owner: owner)
      let scene = try #require(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)

      let validSummary = ListSummary(
        id: "list-valid", name: "Reading", description: "Short description",
        isPrivate: true, ownerID: owner.id.userID)
      let invalidSummary = ListSummary(
        id: "list-over",
        name: "1" + String(repeating: "a", count: 27),
        description: String(repeating: "b", count: 105),
        isPrivate: true,
        ownerID: owner.id.userID)

      let validMetrics = try await renderEditorContentHeight(
        summary: validSummary, owner: owner, manager: manager, scene: scene)
      let invalidMetrics = try await renderEditorContentHeight(
        summary: invalidSummary, owner: owner, manager: manager, scene: scene)

      // At AX5, the three validation messages expand the Form footer instead of truncating.
      #expect(
        invalidMetrics.height > validMetrics.height + 60,
        "Expected validation messages to expand AX5 form footer; valid=\(validMetrics.height) invalid=\(invalidMetrics.height)"
      )
      if let saveEnabled = invalidMetrics.saveEnabled {
        #expect(!saveEnabled)
      }
    }
  }
#endif
