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

private actor EmptyControlsSource: TimelineDataSource {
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

private actor EmptyControlsStubImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    throw ImageLoadError.unavailable
  }
}

/// An empty page whose section controls lead the list, as a profile tab or a community
/// segment with nothing in it: the empty state's estimated height reads the controls' height
/// while the layout engine rebuilds, which once trapped on exclusive access.
@MainActor private struct EmptyControlsHostView: View {
  let query: QueryIdentity
  let account: AccountRef
  let reader: TimelineReader
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool

  var body: some View {
    NavigationStack {
      TimelinePageView(
        query: query, account: account, reader: reader, images: EmptyControlsStubImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
      )
      .sectionControls {
        Text(verbatim: "Controls").frame(maxWidth: .infinity, minHeight: 32)
      }
      .ownsNavigationChrome(false)
      .environment(\.timelinePageVisible, true)
      .navigationTitle("Empty")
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
struct EmptyStateSectionControlsTests {
  private let owner = AccountRef(id: AccountID(userID: "empty-controls"), sessionGeneration: 1)

  private func controllers(in root: UIViewController) -> [TimelineCollectionViewController] {
    var found: [TimelineCollectionViewController] = []
    if let controller = root as? TimelineCollectionViewController { found.append(controller) }
    for child in root.children { found.append(contentsOf: controllers(in: child)) }
    return found
  }

  @Test(.timeLimit(.minutes(1)))
  func emptyPageUnderLeadingSectionControlsLaysOut() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .search, child: "top", filter: "none")
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: EmptyControlsSource([query: ([], EntityDelta())]))
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: EmptyControlsHostView(
        query: query, account: owner, reader: reader, preferences: prefs,
        pool: InlinePlaybackPool()))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      controllers(in: host).contains { $0.appliedItems.contains(.emptyState) }
    }
    let controller = try #require(controllers(in: host).first)
    controller.collectionView.layoutIfNeeded()
    let index = try #require(controller.appliedItems.firstIndex(of: .emptyState))
    let attributes = try #require(
      controller.collectionView.layoutAttributesForItem(at: IndexPath(item: index, section: 0)))
    #expect(attributes.frame.height >= 200)
  }
}
