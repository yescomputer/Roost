import CoreGraphics
import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostPlatform
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

private actor GIFCarouselSource: TimelineDataSource {
  private let entries: [TimelineEntry]
  private let delta: EntityDelta

  init(entries: [TimelineEntry], delta: EntityDelta) {
    self.entries = entries
    self.delta = delta
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    TimelineReadDelivery(
      batch: NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: ticket.binding.query, direction: ticket.direction,
          instructions: [.clear, .add(entries)]),
        issues: []),
      lease: RequestLease(
        credential: CredentialRef(
          account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation),
      receivedAt: Date())
  }

  func validate(_ lease: RequestLease) {}
  func release(_ lease: RequestLease) {}
}

private actor NoImageLoader: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    throw ImageLoadError.unavailable
  }
}

/// A post of six square GIFs, which its carousel shows as portrait tiles narrower than the column.
@Suite(.serialized) @MainActor struct GIFCarouselPlaybackTests {
  private let owner = AccountRef(id: AccountID(userID: "gif-reader"), sessionGeneration: 1)

  private func descendants<View: UIView>(of view: UIView, as type: View.Type) -> [View] {
    view.subviews.flatMap { subview in
      (subview as? View).map { [$0] } ?? descendants(of: subview, as: type)
    }
  }

  private func fixture(query: QueryIdentity) -> ([TimelineEntry], EntityDelta) {
    let authorID = UserIdentity(userID: "author-gif")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("GIF Author")
    author.username = .value("gifauthor")
    let postID = PostIdentity(postID: "gif-post-1")
    var patch = PostPatch(id: postID)
    patch.author = .value(authorID)
    patch.createdAt = .value(Date(timeIntervalSince1970: 1_700_000_000))
    patch.content = .value(
      .plain(TextDocument(rawText: "Six GIFs", textRevision: "rev-1", indexUnit: .utf16)))
    patch.media = .value(
      (1...6).map { index in
        Media(
          id: .remote("gif-\(index)"), kind: .animatedGIF, previewURL: nil, alt: nil, width: 512,
          height: 512, durationMilliseconds: nil,
          variants: [
            MediaVariant(
              url: URL(string: "https://video.twimg.com/tweet_video/gif-\(index).mp4")!,
              contentType: "video/mp4", bitrate: 0)
          ])
      })
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = [patch]
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "entry-gif-1"), sortIndex: "200000",
      content: .item(.post(.present(postID), repost: nil)))
    return ([entry], delta)
  }

  @Test(.timeLimit(.minutes(1)))
  func everyVisibleGIFPlaysAndTheLastOneBecomesCurrent() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .bookmarks, child: "search", filter: "g")
    let (entries, delta) = fixture(query: query)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: GIFCarouselSource(entries: entries, delta: delta))
    let model = TimelinePageModel()
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let pool = InlinePlaybackPool()
    pool.debugProbeSink = DebugProbeSink(playbackURL: { url in
      root.appendingPathComponent(url.lastPathComponent)
    })
    let env = MediaEnvironment(
      isExpensive: false, isConstrained: false, isLowPower: false, connection: .wifi)

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: NoImageLoader(), environment: env,
          model: model, showsLoadedSearch: false)
      }
      .transformEnvironment(\.readingServices) {
        $0.preferences = prefs
        $0.inlinePlaybackPool = pool
      }
      .environment(
        \.timelineFilters,
        TimelineFilters(account: owner.id, revision: 1, rules: .empty, settled: true)
      )
      .environment(\.networkPath, NetworkPathState(generation: 1, isSatisfied: true))
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true)
      .environment(\.timelineOverlayPresented, false))
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      descendants(of: window, as: NativePostMediaView.self).first?.bounds.width ?? 0 > 150
    }
    let carousel = try #require(descendants(of: window, as: NativePostMediaView.self).first)
    let scrollView = try #require(descendants(of: carousel, as: UIScrollView.self).first)
    let tiles = descendants(of: scrollView, as: NativeMediaTileView.self)
      .sorted { $0.frame.minX < $1.frame.minX }
    #expect(tiles.count == 6)
    #expect(tiles[0].bounds.width < scrollView.bounds.width - 100)

    func playing() -> [Int] {
      tiles.indices.filter { tiles[$0].playbackModel?.isSelectedByController == true }
    }
    func mostlyVisible() -> [Int] {
      tiles.indices.filter {
        let shown = tiles[$0].frame.intersection(scrollView.bounds)
        return shown.width >= tiles[$0].frame.width / 2
      }
    }
    #expect(mostlyVisible().count > 1)
    try await waitForNativeFrame { playing() == mostlyVisible() }

    // Swipe to the end, one item at a time.
    for _ in 1..<tiles.count {
      carousel.scrollViewWillBeginDragging(scrollView)
      var target = CGPoint.zero
      withUnsafeMutablePointer(to: &target) {
        unsafe carousel.scrollViewWillEndDragging(
          scrollView, withVelocity: CGPoint(x: 1, y: 0), targetContentOffset: $0)
      }
      scrollView.contentOffset = target
      carousel.scrollViewDidEndDecelerating(scrollView)
    }
    #expect(tiles.last?.config?.isCarouselCurrent == true)
    #expect(mostlyVisible().contains(5))
    try await waitForNativeFrame { playing() == mostlyVisible() }
  }
}
