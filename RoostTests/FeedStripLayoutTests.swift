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
    let strip = try #require(
      scrollViews(host.view).first {
        $0.contentSize.width > $0.bounds.width || $0.bounds.height < 200
      })
    #expect(strip.topEdgeEffect.isHidden)
    #expect(strip.bottomEdgeEffect.isHidden)
  }

  /// In the navigation bar's middle the row stays inside the bar and, when it scrolls, brings
  /// the chosen title into view.
  @Test(arguments: [393.0, 320.0])
  func navigationBarRowStaysInTheBarAndShowsTheChosenTitle(_ width: Double) async throws {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let titles = ["For You", "Following", "Synthetic list", "Another pinned list", "Last one"]
    let host = UIHostingController(
      rootView:
        NavigationStack {
          ScrollView { Color.clear.frame(height: 1800) }
            .navigationTitle("Home").navigationBarTitleDisplayMode(.inline)
            .toolbar {
              ToolbarItem(placement: .topBarLeading) { Color.gray.frame(width: 32, height: 32) }
              ToolbarItem(placement: .principal) {
                FeedStrip(
                  items: titles.indices.map {
                    .init(id: $0, title: Text(verbatim: titles[$0]), identifier: "synthetic-\($0)")
                  }, selection: .constant(titles.count - 1), placement: .navigationBar)
              }
              ToolbarItem(placement: .primaryAction) { Button("New", systemImage: "plus") {} }
            }
        }.frame(width: width))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    func views<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
      (view as? T).map { [$0] } ?? [] + view.subviews.flatMap { views(type, in: $0) }
    }
    func strip() -> UIScrollView? {
      views(UINavigationBar.self, in: host.view).first.flatMap {
        views(UIScrollView.self, in: $0).first { $0.contentSize.width > 0 }
      }
    }
    try await waitForNativeFrame {
      guard let strip = strip() else { return false }
      return strip.contentSize.width > strip.bounds.width
        && strip.contentOffset.x + strip.bounds.width >= strip.contentSize.width - 0.5
    }
    let row = try #require(strip())
    let bar = try #require(views(UINavigationBar.self, in: host.view).first)
    let rowFrame = row.convert(row.bounds, to: bar)
    #expect(rowFrame.minY >= -0.5)
    #expect(rowFrame.maxY <= bar.bounds.height + 0.5)
    // The last title, chosen, is scrolled into view at the row's end.
    #expect(row.contentOffset.x + row.bounds.width >= row.contentSize.width - 0.5)
    #expect(row.topEdgeEffect.isHidden)
  }
}
