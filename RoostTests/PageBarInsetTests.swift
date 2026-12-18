import CoreGraphics
import Foundation
import Observation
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

private actor PageBarScriptedSource: TimelineDataSource {
  private let fixtures: [QueryIdentity: ([TimelineEntry], EntityDelta)]

  init(_ fixtures: [QueryIdentity: ([TimelineEntry], EntityDelta)]) {
    self.fixtures = fixtures
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let query = ticket.binding.query
    let pair = fixtures[query] ?? ([], EntityDelta())
    let batch = NormalizedBatch(
      entities: pair.1,
      patch: TimelinePatch(
        query: query, direction: ticket.direction, instructions: [.clear, .add(pair.0)]),
      issues: [])
    let lease = RequestLease(
      credential: CredentialRef(
        account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: Date())
  }

  func validate(_ lease: RequestLease) {}
  func release(_ lease: RequestLease) {}
}

private actor PageBarStubImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    throw ImageLoadError.unavailable
  }
}

@MainActor @Observable private final class PageBarHostState {
  var selected: QueryIdentity
  var visited: [QueryIdentity]
  var segmentsFrame: CGRect?
  init(selected: QueryIdentity) {
    self.selected = selected
    visited = [selected]
  }
  func select(_ query: QueryIdentity) {
    selected = query
    if !visited.contains(query) { visited.append(query) }
  }
}

/// Pages stacked under `pageSegments`, as Notifications, search results and Communities are.
@MainActor private struct PageBarHostView: View {
  let state: PageBarHostState
  let account: AccountRef
  let reader: TimelineReader
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool

  var body: some View {
    NavigationStack {
      ZStack {
        ForEach(state.visited, id: \.self) { query in
          TimelinePageView(
            query: query, account: account, reader: reader, images: PageBarStubImages(),
            environment: MediaEnvironment(
              isExpensive: false, isConstrained: false, isLowPower: false)
          )
          .ownsNavigationChrome(false)
          .environment(\.timelinePageVisible, state.selected == query)
          .opacity(state.selected == query ? 1 : 0)
          .allowsHitTesting(state.selected == query)
        }
      }
      .pageSegments {
        Text(verbatim: "Segments")
          .frame(maxWidth: .infinity, minHeight: 32)
          .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
            state.segmentsFrame = $0
          }
      }
      .navigationTitle("Pages")
      .navigationBarTitleDisplayMode(.inline)
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.inlinePlaybackPool = pool
    }
    .environment(
      \.timelineFilters,
      TimelineFilters(account: account.id, revision: 1, rules: .empty, settled: true)
    )
    .environment(\.networkPath, NetworkPathState(generation: 1, isSatisfied: true))
    .environment(\.scenePhase, .active)
    .environment(\.timelineOverlayPresented, false)
  }
}

@Suite(.serialized)
@MainActor
struct PageBarInsetTests {
  private let owner = AccountRef(id: AccountID(userID: "page-bar-inset"), sessionGeneration: 1)

  private func controllers(in root: UIViewController) -> [TimelineCollectionViewController] {
    var found: [TimelineCollectionViewController] = []
    if let controller = root as? TimelineCollectionViewController { found.append(controller) }
    for child in root.children { found.append(contentsOf: controllers(in: child)) }
    return found
  }

  private func makePosts(query: QueryIdentity, prefix: String, count: Int)
    -> ([TimelineEntry], EntityDelta)
  {
    let authorID = UserIdentity(userID: "author-\(prefix)")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Author \(prefix)")
    author.username = .value("author_\(prefix)")
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    for index in 0..<count {
      let postID = PostIdentity(postID: "\(prefix)-post-\(index)")
      var patch = PostPatch(id: postID)
      patch.author = .value(authorID)
      patch.createdAt = .value(Date(timeIntervalSince1970: 1_700_000_000 - Double(index * 60)))
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "[\(prefix) #\(index)] "
              + String(repeating: "A line of text under the segments. ", count: 6),
            textRevision: "rev-1", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-\(prefix)-\(index)"),
          sortIndex: String(200_000 - index),
          content: .item(.post(.present(postID), repost: nil))))
    }
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts
    return (entries, delta)
  }

  /// The first row's top in window coordinates.
  private func firstRowTop(of controller: TimelineCollectionViewController, in window: UIWindow)
    -> CGFloat?
  {
    let collection = controller.collectionView
    collection.layoutIfNeeded()
    guard collection.numberOfSections > 0, collection.numberOfItems(inSection: 0) > 0,
      let attributes = collection.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))
    else { return nil }
    return collection.convert(attributes.frame, to: window).minY
  }

  @Test(.timeLimit(.minutes(1)))
  func firstRowStartsBelowPageSegmentsForLongShortAndSwitchedPages() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let long = QueryIdentity(account: owner.id, timeline: .search, child: "top", filter: "bars")
    let short = QueryIdentity(
      account: owner.id, timeline: .search, child: "latest", filter: "bars")
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: PageBarScriptedSource([
        long: makePosts(query: long, prefix: "long", count: 14),
        short: makePosts(query: short, prefix: "short", count: 1),
      ]))
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let state = PageBarHostState(selected: long)

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: PageBarHostView(
        state: state, account: owner, reader: reader, preferences: prefs,
        pool: InlinePlaybackPool()))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    func controller(_ query: QueryIdentity) -> TimelineCollectionViewController? {
      controllers(in: host).first { $0.currentInput?.query == query }
    }
    /// The bar's bottom edge: the segments plus the bar's own padding under them.
    func barBottom() -> CGFloat? {
      state.segmentsFrame.map { $0.maxY + ReadingStyle.componentSpacing }
    }

    // A first visit to a page with more rows than fit: its first row is wholly under the bar.
    try await waitForNativeFrame {
      guard let c = controller(long), let top = firstRowTop(of: c, in: window),
        let bottom = barBottom()
      else { return false }
      return (c.currentInput?.rows.count ?? 0) >= 10 && top >= bottom - 0.5
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    let longController = try #require(controller(long))
    let longTop = try #require(firstRowTop(of: longController, in: window))
    #expect(longTop >= (barBottom() ?? .infinity) - 0.5)
    #expect(longController.collectionView.adjustedContentInset.top >= (barBottom() ?? 0) - 0.5)

    // Switching to a page whose one row is shorter than the viewport: it starts there too.
    state.select(short)
    try await waitForNativeFrame {
      guard let c = controller(short), let top = firstRowTop(of: c, in: window),
        let bottom = barBottom()
      else { return false }
      return (c.currentInput?.rows.count ?? 0) == 1 && top >= bottom - 0.5
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    let shortController = try #require(controller(short))
    #expect(try #require(firstRowTop(of: shortController, in: window)) >= barBottom()! - 0.5)

    // Back to the first page: still at its top, under the bar.
    state.select(long)
    for _ in 0..<4 { try await nextNativeFrame() }
    #expect(try #require(firstRowTop(of: longController, in: window)) >= barBottom()! - 0.5)
  }
}
