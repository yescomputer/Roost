import Foundation
import RoostDomain
import RoostIdentity
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

private actor HistoryPageStore: ReadingHistoryStoring {
  private let saved: [ReadingHistoryEntry]
  init(_ saved: [ReadingHistoryEntry]) { self.saved = saved }

  func entries(_ posts: [PostIdentity], owner: AccountRef, now: Date) -> [ReadingHistoryEntry] {
    saved.filter { posts.contains($0.id) }
  }
  func read(
    owner: AccountRef, query: ReadingHistoryQuery, cursor: ReadingHistoryCursor?, limit: Int,
    now: Date
  ) -> ReadingHistoryPage {
    ReadingHistoryPage(entries: saved, next: nil, retentionDays: 90, unreadableCount: 0)
  }
  func delete(_ post: PostIdentity?, owner: AccountRef, now: Date) {}
  func setRetention(days: Int, owner: AccountRef, now: Date) {}
}

/// The filters live in the bar's menu, so the list starts right under the search field; on a
/// phone it keeps the system's margins, without which its cards turn into square full-width bands.
@Suite(.serialized) @MainActor struct ReadingHistoryPageTests {
  private let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-history"), sessionGeneration: 1)

  private func descendants<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
    ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { descendants(type, in: $0) }
  }

  @Test func listStartsUnderTheSearchFieldInsetFromTheEdges() async throws {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let now = Date()
    let store = HistoryPageStore(
      (0..<6).map { index in
        ReadingHistoryEntry(
          id: PostIdentity(postID: "\(index)"),
          lastObservedAt: now.addingTimeInterval(-Double(index) * 600), observationOrder: 0,
          content: ReadingHistoryContent(
            text: "SYNTHETIC saved words of post \(index), long enough to take a second line.",
            authorName: "Reader \(index)", authorHandle: "reader\(index)",
            kinds: [.text]), status: .saved)
      })
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: TabView {
        Tab("Home", systemImage: "house") {
          NavigationStack {
            ReadingHistoryView(account: owner, store: store)
              .navigationBarTitleDisplayMode(.inline)
          }
        }
      }
      .environment(\.locale, Locale(identifier: "zh-Hans"))
      .environment(\.dynamicTypeSize, .large))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    func list() -> UICollectionView? { descendants(UICollectionView.self, in: host.view).first }
    func firstRow() -> CGRect? {
      list().flatMap { list in
        list.visibleCells.map { list.convert($0.frame, to: nil) }
          .filter { $0.height > 44 }.min { $0.minY < $1.minY }
      }
    }
    try await waitForNativeFrame { firstRow() != nil }
    let row = try #require(firstRow())
    let search = try #require(descendants(UISearchTextField.self, in: host.view).first)
    let field = search.convert(search.bounds, to: nil)
    #expect(row.minY >= field.maxY && row.minY - field.maxY < 24)
    if window.bounds.width < ReadingStyle.readingWidth {
      #expect(row.minX >= 12)
      #expect(row.maxX <= window.bounds.width - 12)
    }
  }
}
