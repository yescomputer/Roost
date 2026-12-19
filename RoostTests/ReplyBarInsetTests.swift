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

private actor ReplyBarScriptedSource: TimelineDataSource {
  private let fixture: (QueryIdentity, [TimelineEntry], EntityDelta)

  init(_ query: QueryIdentity, _ entries: [TimelineEntry], _ delta: EntityDelta) {
    fixture = (query, entries, delta)
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let query = ticket.binding.query
    let found = query == fixture.0
    let batch = NormalizedBatch(
      entities: found ? fixture.2 : EntityDelta(),
      patch: TimelinePatch(
        query: query, direction: ticket.direction,
        instructions: [.clear, .add(found ? fixture.1 : [])]),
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

private actor ReplyBarStubImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    throw ImageLoadError.unavailable
  }
}

/// A post page in a stack, as a tab shows one, with an editor to open and the tab's room for a
/// page's bottom bar.
@MainActor private struct ReplyBarHostView: View {
  let query: QueryIdentity
  let account: AccountRef
  let reader: TimelineReader
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool
  let clearance: BottomBarClearance

  var body: some View {
    NavigationStack {
      TimelinePageView(
        query: query, account: account, reader: reader, images: ReplyBarStubImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
      )
      .navigationTitle("Post")
      .navigationBarTitleDisplayMode(.inline)
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.inlinePlaybackPool = pool
    }
    .transformEnvironment(\.postActions) { $0.compose = ComposeOpener(open: { _, _ in }) }
    .transformEnvironment(\.postContext) { $0.bottomBarClearance = clearance }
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
struct ReplyBarInsetTests {
  private let owner = AccountRef(id: AccountID(userID: "reply-bar-inset"), sessionGeneration: 1)

  private func controllers(in root: UIViewController) -> [TimelineCollectionViewController] {
    var found: [TimelineCollectionViewController] = []
    if let controller = root as? TimelineCollectionViewController { found.append(controller) }
    for child in root.children { found.append(contentsOf: controllers(in: child)) }
    return found
  }

  /// The focused post first, then its replies, longer together than the screen.
  private func makeConversation(query: QueryIdentity, focal: String, replies: Int)
    -> ([TimelineEntry], EntityDelta)
  {
    let authorID = UserIdentity(userID: "reply-bar-author")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Author")
    author.username = .value("reply_bar_author")
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    for index in 0...replies {
      let postID = PostIdentity(postID: index == 0 ? focal : "reply-\(index)")
      var patch = PostPatch(id: postID)
      patch.author = .value(authorID)
      patch.createdAt = .value(Date(timeIntervalSince1970: 1_700_000_000 + Double(index * 60)))
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "[#\(index)] " + String(repeating: "A reply long enough to wrap. ", count: 5),
            textRevision: "rev-1", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-\(index)"),
          sortIndex: String(200_000 - index),
          content: .item(.post(.present(postID), repost: nil))))
    }
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts
    return (entries, delta)
  }

  @Test(.timeLimit(.minutes(1)))
  func theLastReplyScrollsClearOfTheReplyBar() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let focal = "reply-bar-focal"
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: focal)
    let (entries, delta) = makeConversation(query: query, focal: focal, replies: 14)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ReplyBarScriptedSource(query, entries, delta))
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let clearance = BottomBarClearance()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: ReplyBarHostView(
        query: query, account: owner, reader: reader, preferences: prefs,
        pool: InlinePlaybackPool(), clearance: clearance))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    func controller() -> TimelineCollectionViewController? {
      controllers(in: host).first { $0.currentInput?.query == query }
    }
    // The focused post is known, so the bar is there and has told the tab its height.
    try await waitForNativeFrame {
      guard let c = controller() else { return false }
      return (c.currentInput?.rows.count ?? 0) >= 10 && clearance.height > 0
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    let barHeight = clearance.height
    // A 44 pt capsule with its padding above and below.
    #expect(barHeight >= ReadingStyle.minimumTap)

    let collection = try #require(controller()).collectionView
    #expect(collection.adjustedContentInset.bottom >= barHeight - 0.5)

    // Scrolled to the end, the last reply ends above the bar. Rows below the screen size
    // themselves as they come in, so the end is found again until it stays put.
    var previousEnd = CGFloat.nan
    for _ in 0..<12 {
      collection.layoutIfNeeded()
      let end = max(
        -collection.adjustedContentInset.top,
        collection.contentSize.height - collection.bounds.height
          + collection.adjustedContentInset.bottom)
      if abs(end - previousEnd) < 0.5 { break }
      previousEnd = end
      collection.setContentOffset(CGPoint(x: 0, y: end), animated: false)
      for _ in 0..<2 { try await nextNativeFrame() }
    }
    collection.layoutIfNeeded()
    let last = collection.numberOfItems(inSection: collection.numberOfSections - 1) - 1
    let attributes = try #require(
      collection.layoutAttributesForItem(
        at: IndexPath(item: last, section: collection.numberOfSections - 1)))
    let lastBottom = collection.convert(attributes.frame, to: window).maxY
    let barTop = window.bounds.maxY - window.safeAreaInsets.bottom - barHeight
    #expect(lastBottom <= barTop + 0.5)
  }
}
