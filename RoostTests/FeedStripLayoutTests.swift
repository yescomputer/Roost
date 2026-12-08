import Observation
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

@MainActor @Observable private final class FeedStripGeometry {
  var frame = CGRect.zero
}

@Suite(.serialized) @MainActor struct FeedStripLayoutTests {
  @Test(arguments: [320.0, 850.0])
  func horizontalControlsStayCompactWithoutANavigationBackdrop(_ width: Double) async throws {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let geometry = FeedStripGeometry()
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView:
        NavigationStack {
          VStack(spacing: 0) {
            HStack {
              FeedStrip(
                items: [
                  .init(id: 0, title: Text("For You"), identifier: "synthetic-ranked"),
                  .init(id: 1, title: Text("Following"), identifier: "synthetic-latest"),
                  .init(
                    id: 2, title: Text("Synthetic pinned timeline"), identifier: "synthetic-pinned"),
                ], selection: .constant(0)
              )
              .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
                geometry.frame = $0
              }
              Image(systemName: "plus").frame(width: 44, height: 44)
            }
            ScrollView { Color.clear.frame(height: 1800) }
          }.navigationTitle("Home").navigationBarTitleDisplayMode(.inline)
        }.frame(width: width).environment(\.colorScheme, .dark))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await waitForNativeFrame { geometry.frame.height >= 44 }
    #expect(geometry.frame.height <= 60)
    #expect(geometry.frame.minY >= host.view.safeAreaInsets.top)
    func scrollViews(_ view: UIView) -> [UIScrollView] {
      (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }
    if #available(iOS 26, *) {
      let strip = try #require(
        scrollViews(host.view).first {
          $0.contentSize.width > $0.bounds.width || $0.bounds.height < 200
        })
      #expect(strip.topEdgeEffect.isHidden)
      #expect(strip.bottomEdgeEffect.isHidden)
    }
  }
}
