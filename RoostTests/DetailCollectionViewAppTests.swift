import AVFoundation
import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

private actor DetailCollectionImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

private actor ScriptedDetailSource: TimelineDataSource {
  enum Step: Sendable {
    case fail(any Error)
    case succeed([TimelineEntry], EntityDelta)
  }
  private var steps: [Step]
  init(_ steps: [Step]) { self.steps = steps }
  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let step = steps.isEmpty ? .fail(URLError(.timedOut)) : steps.removeFirst()
    switch step {
    case .fail(let error):
      throw error
    case .succeed(let entries, let delta):
      let batch = NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: ticket.binding.query, direction: ticket.direction,
          instructions: [.clear, .add(entries)]),
        issues: [])
      let lease = RequestLease(
        credential: CredentialRef(
          account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation)
      return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: Date())
    }
  }
  func validate(_ lease: RequestLease) {}
  func release(_ lease: RequestLease) {}
}

@MainActor
private final class DetailFrameAnchorSampler: NSObject {
  struct Sample: Sendable {
    let offsetY: CGFloat
    let topInset: CGFloat
    let rowMinY: CGFloat?
    let drift: CGFloat?
  }

  private var displayLink: CADisplayLink?
  private let expectedRelativeTopY: CGFloat
  private let measure: @MainActor () -> (offsetY: CGFloat, topInset: CGFloat, rowMinY: CGFloat?)
  private(set) var samples: [Sample] = []

  init(
    expectedRelativeTopY: CGFloat,
    measure: @escaping @MainActor () -> (offsetY: CGFloat, topInset: CGFloat, rowMinY: CGFloat?)
  ) {
    self.expectedRelativeTopY = expectedRelativeTopY
    self.measure = measure
    super.init()
  }

  func recordNow() {
    let m = measure()
    let rel = m.rowMinY.map { $0 - (m.offsetY + m.topInset) }
    let drift = rel.map { abs($0 - expectedRelativeTopY) }
    samples.append(
      Sample(offsetY: m.offsetY, topInset: m.topInset, rowMinY: m.rowMinY, drift: drift))
  }

  func start() {
    stop()
    let link = CADisplayLink(target: self, selector: #selector(onTick))
    displayLink = link
    link.add(to: .main, forMode: .common)
  }

  @objc private func onTick() { recordNow() }

  func stop() {
    displayLink?.invalidate()
    displayLink = nil
  }

  var maxDrift: CGFloat { samples.compactMap(\.drift).max() ?? .nan }
  var finalDrift: CGFloat { samples.last?.drift ?? .nan }
}

@Suite(.serialized) @MainActor struct DetailCollectionViewAppTests {
  private let owner = AccountRef(id: AccountID(userID: "detail-cv-reader"), sessionGeneration: 1)

  private func findCollectionView(in view: UIView) -> UICollectionView? {
    if let cv = view as? UICollectionView, cv.accessibilityIdentifier == "timeline-page" {
      return cv
    }
    return view.subviews.lazy.compactMap(findCollectionView).first
  }

  private func findControls(in view: UIView, id: String) -> [BoundedPostControl] {
    var result: [BoundedPostControl] = []
    if let control = view as? BoundedPostControl, control.accessibilityIdentifier == id {
      result.append(control)
    }
    for sub in view.subviews {
      result.append(contentsOf: findControls(in: sub, id: id))
    }
    return result
  }

  private func findAccessibilityFrame(withID id: String, in view: UIView) -> CGRect? {
    if view.accessibilityIdentifier == id {
      return view.convert(view.bounds, to: nil)
    }
    if let elements = view.accessibilityElements {
      for element in elements {
        if let found = findAccessibilityFrame(withID: id, inElement: element) {
          return found
        }
      }
    }
    for sub in view.subviews {
      if let found = findAccessibilityFrame(withID: id, in: sub) { return found }
    }
    return nil
  }

  private func findAccessibilityFrame(withID id: String, inElement element: Any) -> CGRect? {
    if let identifiable = element as? any UIAccessibilityIdentification,
      identifiable.accessibilityIdentifier == id,
      let object = element as? NSObject
    {
      let frame = object.accessibilityFrame
      if frame.width > 0, frame.height > 0 { return frame }
    }
    if let view = element as? UIView {
      return findAccessibilityFrame(withID: id, in: view)
    }
    if let object = element as? NSObject, let children = object.accessibilityElements {
      for child in children {
        if let found = findAccessibilityFrame(withID: id, inElement: child) { return found }
      }
    }
    return nil
  }

  private func findPlayerLayers(in layer: CALayer) -> [AVPlayerLayer] {
    var result: [AVPlayerLayer] = []
    if let playerLayer = layer as? AVPlayerLayer { result.append(playerLayer) }
    for sub in layer.sublayers ?? [] {
      result.append(contentsOf: findPlayerLayers(in: sub))
    }
    return result
  }

  private func makeThreadBatch(
    query: QueryIdentity,
    focalID: PostIdentity,
    ancestors: [(entryID: String, postID: String, text: String)],
    focalText: String,
    replyCount: Int,
    longReplies: Bool = false,
    focalVideoURL: URL? = nil
  ) -> ([TimelineEntry], EntityDelta) {
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    let authorID = UserIdentity(userID: "thread-author")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Thread Author")
    author.username = .value("thread_author")

    var sort = 100_000
    for anc in ancestors {
      let id = PostIdentity(postID: anc.postID)
      var patch = PostPatch(id: id)
      patch.author = .value(authorID)
      patch.content = .value(
        .plain(
          TextDocument(rawText: anc.text, textRevision: "rev-\(anc.postID)", indexUnit: .utf16))
      )
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: anc.entryID),
          sortIndex: String(sort),
          content: .item(.post(.present(id), repost: nil))))
      sort -= 10
    }

    var focalPatch = PostPatch(id: focalID)
    focalPatch.author = .value(authorID)
    focalPatch.content = .value(
      .plain(TextDocument(rawText: focalText, textRevision: "rev-focal", indexUnit: .utf16)))
    if let focalVideoURL {
      focalPatch.media = .value([
        Media(
          id: .remote("focal-video-1"),
          kind: .video,
          previewURL: nil,
          alt: "Synthetic detail video",
          width: 320,
          height: 180,
          durationMilliseconds: 1000,
          variants: [MediaVariant(url: focalVideoURL, contentType: "video/mp4", bitrate: nil)])
      ])
    }
    posts.append(focalPatch)
    entries.append(
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "tweet-focal"),
        sortIndex: String(sort),
        content: .item(.post(.present(focalID), repost: nil))))
    sort -= 10

    if replyCount > 0 {
      for idx in 1...replyCount {
        let id = PostIdentity(postID: "reply-\(idx)")
        var patch = PostPatch(id: id)
        patch.author = .value(authorID)
        let text: String
        if longReplies {
          text =
            "Reply \(idx) opening line.\n"
            + (1...12).map { "Reply \(idx) collapsible line \($0) for state reuse check." }
            .joined(separator: "\n")
        } else {
          let extra = String(repeating: "Reply \(idx) conversation context. ", count: 2 + (idx % 4))
          text = "Reply \(idx): \(extra)"
        }
        patch.content = .value(
          .plain(TextDocument(rawText: text, textRevision: "rev-r-\(idx)", indexUnit: .utf16)))
        posts.append(patch)
        entries.append(
          TimelineEntry(
            id: EntryIdentity(query: query, entryID: "tweet-reply-\(idx)"),
            sortIndex: String(sort),
            content: .item(.post(.present(id), repost: nil))))
        sort -= 10
      }
    }

    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts
    return (entries, delta)
  }

  private func mountWindow<V: View>(_ rootView: V) throws -> (
    UIWindow, UIHostingController<V>, UIWindow?
  ) {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: rootView)
    window.rootViewController = host
    window.makeKeyAndVisible()
    return (window, host, previousKey)
  }

  private func makeTinyMP4File() throws -> URL {
    let encoded =
      "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAA8dtZGF0AAACrQYF//+p3EXpvebZSLeWLNgg2SPu73gyNjQgLSBjb3JlIDE2NCByMzEwOCAzMWUxOWY5IC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyMyAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDExMyBtZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTEgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0zIGJfcHlyYW1pZD0yIGJfYWRhcHQ9MSBiX2JpYXM9MCBkaXJlY3Q9MSB3ZWlnaHRiPTEgb3Blbl9nb3A9MCB3ZWlnaHRwPTIga2V5aW50PTI1MCBrZXlpbnRfbWluPTQgc2NlbmVjdXQ9NDAgaW50cmFfcmVmcmVzaD0wIHJjX2xvb2thaGVhZD00MCByYz1jcmYgbWJ0cmVlPTEgY3JmPTIzLjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MToxLjAwAIAAAAAgZYiEABL//ujJ/MspLmdQrkeXSKdpxzCPR0j/rkHZk/EAAAAJQZojbEEP/qqW3gIATGF2YzYxLjE5LjEwMQACMEAOAAAACEGeQXiCPwxZARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcAAAAIAZ5iakEPD0gBGCAHARggBwEYIAcBGCAHARggBwEYIAcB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"
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(
      "detail-cv-video-\(UUID()).mp4")
    try #require(Data(base64Encoded: encoded)).write(to: file, options: .atomic)
    return file
  }

  // MARK: - 1. Per-Frame DisplayLink Sampling on Ancestor Insertion

  @Test(.timeLimit(.minutes(1)))
  func ancestorInsertionZeroDriftWithDisplayLinkSampling() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let focalID = PostIdentity(postID: "cv-anc-focal")
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: focalID.postID)
    let focalText =
      "Focal headline for CADisplayLink sampling.\n"
      + (1...6).map { "Focal body line \($0) providing stable height." }.joined(separator: "\n")

    let initial = makeThreadBatch(
      query: query, focalID: focalID, ancestors: [], focalText: focalText, replyCount: 14)
    let withAncestors = makeThreadBatch(
      query: query, focalID: focalID,
      ancestors: [
        ("tweet-anc-1", "anc-1", String(repeating: "Ancestor 1 context line. ", count: 8)),
        ("tweet-anc-2", "anc-2", String(repeating: "Ancestor 2 context line. ", count: 10)),
      ],
      focalText: focalText, replyCount: 14)

    let source = ScriptedDetailSource([
      .succeed(initial.0, initial.1),
      .succeed(withAncestors.0, withAncestors.1),
    ])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()

    let (window, host, prevKey) = try mountWindow(
      NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: DetailCollectionImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          model: model
        )
        .navigationTitle("Post")
        .navigationBarTitleDisplayMode(.inline)
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 15 && self.findCollectionView(in: host.view) != nil
    }
    let cv = try #require(findCollectionView(in: host.view))
    let controller = try #require(cv.delegate as? TimelineCollectionViewController)
    let focalItem = TimelineListItemID.row(.focal(query, owner))
    let focalBefore = try #require(controller.layout.frame(for: focalItem))

    // Reader scrolls 60 pt into focal post.
    let intraRowOffset: CGFloat = 60
    cv.setContentOffset(
      CGPoint(x: 0, y: focalBefore.minY + intraRowOffset - cv.adjustedContentInset.top),
      animated: false)
    cv.layoutIfNeeded()
    try await nextNativeFrame()

    let sampler = DetailFrameAnchorSampler(expectedRelativeTopY: -intraRowOffset) {
      (
        offsetY: cv.contentOffset.y,
        topInset: cv.adjustedContentInset.top,
        rowMinY: controller.layout.frame(for: focalItem)?.minY
      )
    }
    sampler.recordNow()
    sampler.start()
    defer { sampler.stop() }

    model.load(.refresh)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 17
    }
    for _ in 0..<12 { try await nextNativeFrame() }
    sampler.stop()

    let focalAfter = try #require(controller.layout.frame(for: focalItem))
    #expect(focalAfter.minY - focalBefore.minY > 140)
    #expect(sampler.maxDrift <= 0.5)
    #expect(sampler.finalDrift <= 0.5)
  }

  // MARK: - 2. Short Thread Trailing Space Shrinks & Never Oscillates

  @Test(.timeLimit(.minutes(1)))
  func shortThreadTrailingSpaceShrinksAsRepliesGrowWithoutOscillation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let focalID = PostIdentity(postID: "cv-short-focal")
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: focalID.postID)
    let focalText = "Short thread focal post.\nLine 2.\nLine 3.\nLine 4."
    let ancestors = [
      ("tweet-anc-1", "anc-1", String(repeating: "Short thread ancestor 1. ", count: 6)),
      ("tweet-anc-2", "anc-2", String(repeating: "Short thread ancestor 2. ", count: 6)),
    ]

    let batch1 = makeThreadBatch(
      query: query, focalID: focalID, ancestors: ancestors, focalText: focalText, replyCount: 1)
    let batch3 = makeThreadBatch(
      query: query, focalID: focalID, ancestors: ancestors, focalText: focalText, replyCount: 3)
    let batch12 = makeThreadBatch(
      query: query, focalID: focalID, ancestors: ancestors, focalText: focalText, replyCount: 12)

    let source = ScriptedDetailSource([
      .succeed(batch1.0, batch1.1),
      .succeed(batch3.0, batch3.1),
      .succeed(batch12.0, batch12.1),
    ])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()

    let (window, host, prevKey) = try mountWindow(
      NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: DetailCollectionImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          model: model
        )
        .navigationTitle("Post")
        .navigationBarTitleDisplayMode(.inline)
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 4 && self.findCollectionView(in: host.view) != nil
    }
    let cv = try #require(findCollectionView(in: host.view))
    let controller = try #require(cv.delegate as? TimelineCollectionViewController)
    for _ in 0..<3 { try await nextNativeFrame() }

    let inset1 = controller.shortThreadTrailingInset
    #expect(inset1 > 150)

    // Re-evaluating across repeated frames must not oscillate or grow.
    var samples: [CGFloat] = [inset1]
    for _ in 0..<5 {
      _ = controller.updateShortThreadTrailingInsetIfNeeded()
      cv.layoutIfNeeded()
      try await nextNativeFrame()
      samples.append(controller.shortThreadTrailingInset)
    }
    #expect((samples.max() ?? 0) - (samples.min() ?? 0) <= 0.5)

    // Replies grow to 3 -> trailing space shrinks.
    model.load(.refresh)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 6
    }
    for _ in 0..<3 { try await nextNativeFrame() }
    let inset3 = controller.shortThreadTrailingInset
    #expect(inset3 < inset1)

    // Replies grow to 12 -> thread fills viewport, trailing space drops to 0.
    model.load(.refresh)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 15
    }
    for _ in 0..<3 { try await nextNativeFrame() }
    #expect(controller.shortThreadTrailingInset == 0)
  }

  // MARK: - 3 & 4. First Display Lands on Far Saved Anchor + Upward Scroll Through Unmeasured Rows

  @Test(.timeLimit(.minutes(1)))
  func firstDisplayLandsOnFarSavedAnchorAndUpwardScrollDoesNotJump() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let focalID = PostIdentity(postID: "cv-far-focal")
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: focalID.postID)
    let (entries, delta) = makeThreadBatch(
      query: query, focalID: focalID, ancestors: [], focalText: "Far anchor focal post.",
      replyCount: 119)

    // Seed disk cache with 120 rows and a saved ViewportAnchor at reply 75 + 36 pt.
    let seederStore = TimelineStore()
    let binding = try await seederStore.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await seederStore.begin(.refresh, binding: binding)
    try await seederStore.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.clear, .add(entries)]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    try await seederStore.setViewport(
      ViewportAnchor(entryID: "tweet-reply-75", offset: 36), binding: binding, observation: 1)
    let writeTicket = try await cache.prepareWrite(query: query, owner: owner)
    try await cache.write(seederStore.archive(binding), ticket: writeTicket)
    await seederStore.unbind(binding)

    let reader = TimelineReader(
      store: TimelineStore(), cache: cache, source: ScriptedDetailSource([]))
    let model = TimelinePageModel()

    let (window, host, prevKey) = try mountWindow(
      NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: DetailCollectionImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          model: model
        )
        .navigationTitle("Post")
        .navigationBarTitleDisplayMode(.inline)
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 120 && self.findCollectionView(in: host.view) != nil
    }
    let cv = try #require(findCollectionView(in: host.view))
    let controller = try #require(cv.delegate as? TimelineCollectionViewController)
    let targetItem = TimelineListItemID.row(
      .entry(EntryIdentity(query: query, entryID: "tweet-reply-75")))
    let targetFrame = try #require(controller.layout.frame(for: targetItem))
    let actualVisibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
    #expect(abs(actualVisibleTop - (targetFrame.minY + 36)) <= 1.0)

    // Scroll upward 12 steps of 200 pt through previously unmeasured rows (< 75) and assert no jump.
    var maxAbsJump: CGFloat = 0
    for _ in 0..<12 {
      let visibleIPs = cv.indexPathsForVisibleItems.sorted()
      guard let refIP = visibleIPs.dropFirst().first ?? visibleIPs.first,
        let refFrameBefore = cv.layoutAttributesForItem(at: refIP)?.frame
      else { break }
      let offsetBefore = cv.contentOffset.y
      let topInset = cv.adjustedContentInset.top
      let visualYBefore = refFrameBefore.minY - (offsetBefore + topInset)

      let requestedY = max(-topInset, offsetBefore - 200)
      let requestedDelta = offsetBefore - requestedY
      cv.setContentOffset(CGPoint(x: 0, y: requestedY), animated: false)
      cv.layoutIfNeeded()
      try await nextNativeFrame()
      cv.layoutIfNeeded()

      guard let refFrameAfter = cv.layoutAttributesForItem(at: refIP)?.frame else { continue }
      let visualYAfter = refFrameAfter.minY - (cv.contentOffset.y + cv.adjustedContentInset.top)
      let jump = abs(visualYAfter - (visualYBefore + requestedDelta))
      maxAbsJump = max(maxAbsJump, jump)
    }
    #expect(maxAbsJump <= 1.5, "Upward scroll through unmeasured rows jumped by \(maxAbsJump) pt")
  }

  // MARK: - 5. User Drag Permanently Cancels In-Flight Restore

  @Test(.timeLimit(.minutes(1)))
  func userDragCancelsInFlightRestoreAndBlocksLateCallbacks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let focalID = PostIdentity(postID: "cv-drag-focal")
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: focalID.postID)
    let (entries, delta) = makeThreadBatch(
      query: query, focalID: focalID, ancestors: [], focalText: "Drag cancel focal.",
      replyCount: 40)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ScriptedDetailSource([.succeed(entries, delta)]))
    let model = TimelinePageModel()

    let (window, host, prevKey) = try mountWindow(
      NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: DetailCollectionImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          model: model
        )
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 41 && self.findCollectionView(in: host.view) != nil
    }
    let cv = try #require(findCollectionView(in: host.view))
    let controller = try #require(cv.delegate as? TimelineCollectionViewController)
    let targetItem = TimelineListItemID.row(
      .entry(EntryIdentity(query: query, entryID: "tweet-reply-20")))

    let rawToken = controller.restoreStateMachine.beginRestore(
      targetID: targetItem, intraRowOffset: 24)
    let token = try #require(rawToken)
    #expect(controller.restoreStateMachine.canApply(token: token))

    // Simulate user starting to drag -> cancels in-flight token immediately and permanently.
    controller.scrollViewWillBeginDragging(cv)
    #expect(!controller.restoreStateMachine.canApply(token: token))
    #expect(controller.restoreStateMachine.state == .cancelledByUser(token))

    // Even after drag ends, the old token remains permanently cancelled.
    controller.scrollViewDidEndDragging(cv, willDecelerate: false)
    #expect(!controller.restoreStateMachine.canApply(token: token))
  }

  // MARK: - 6. Cell Reuse Isolation & Page RowStateStore Restoration

  @Test(.timeLimit(.minutes(1)))
  func cellReuseDoesNotLeakExpandedStateAndRestoresFromPageRowStateStore() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let focalID = PostIdentity(postID: "cv-reuse-focal")
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: focalID.postID)
    let (entries, delta) = makeThreadBatch(
      query: query, focalID: focalID, ancestors: [], focalText: "Short focal.",
      replyCount: 60, longReplies: true)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ScriptedDetailSource([.succeed(entries, delta)]))
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.collapseLongPosts, value: "on")
    preferences.set(.postLineLimit, value: "4")
    await preferences.flush()

    let model = TimelinePageModel()
    let (window, host, prevKey) = try mountWindow(
      NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: DetailCollectionImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          model: model
        )
      }
      .transformEnvironment(\.readingServices) { $0.preferences = preferences }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    let showLessTitle = String(localized: "Show less")
    let showMoreTitle = String(localized: "Show more")

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host.view),
        let reply1Cell = cv.cellForItem(at: IndexPath(item: 1, section: 0))
      else { return false }
      return !self.findControls(in: reply1Cell, id: "post-expand").isEmpty
    }
    let cv = try #require(findCollectionView(in: host.view))
    let reply1Cell = try #require(cv.cellForItem(at: IndexPath(item: 1, section: 0)))
    let reply1Expand = try #require(findControls(in: reply1Cell, id: "post-expand").first)
    #expect(reply1Expand.currentTitle == showMoreTitle)

    // Expand reply 1.
    reply1Expand.sendActions(for: .touchUpInside)
    try await waitForNativeFrame {
      cv.layoutIfNeeded()
      guard let c = cv.cellForItem(at: IndexPath(item: 1, section: 0)),
        let b = self.findControls(in: c, id: "post-expand").first
      else { return false }
      return b.currentTitle == showLessTitle
    }

    // Scroll far down past reply 40 so reply 1's cell is recycled; none of the visible lower cells
    // may inherit reply 1's expanded state.
    var y: CGFloat = 0
    while y < 5000 {
      y += 400
      let maxOffset = max(0, cv.contentSize.height - cv.bounds.height)
      cv.setContentOffset(CGPoint(x: 0, y: min(y, maxOffset)), animated: false)
      cv.layoutIfNeeded()
      try await nextNativeFrame()
      if cv.indexPathsForVisibleItems.contains(where: { $0.item >= 35 }) { break }
    }
    try await nextNativeFrame()
    for ip in cv.indexPathsForVisibleItems where ip.item >= 20 {
      if let cell = cv.cellForItem(at: ip),
        let btn = findControls(in: cell, id: "post-expand").first
      {
        #expect(
          btn.currentTitle == showMoreTitle, "Row \(ip.item) leaked expanded state across reuse")
      }
    }

    // Scroll back to top and verify reply 1 restored its expanded state from TimelineRowStateStore.
    cv.setContentOffset(CGPoint(x: 0, y: -cv.adjustedContentInset.top), animated: false)
    cv.layoutIfNeeded()
    try await waitForNativeFrame {
      cv.layoutIfNeeded()
      guard let c = cv.cellForItem(at: IndexPath(item: 1, section: 0)),
        let b = self.findControls(in: c, id: "post-expand").first
      else { return false }
      return b.currentTitle == showLessTitle
    }
  }

  // MARK: - 7. Scrolling Cell Offscreen Deterministically Ends Exposure & Releases Player

  @Test(.timeLimit(.minutes(1)))
  func scrollingCellOffscreenEndsExposureAndReleasesInlinePlayer() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let clipURL = try makeTinyMP4File()
    defer { try? FileManager.default.removeItem(at: clipURL) }

    let focalID = PostIdentity(postID: "cv-video-focal")
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: focalID.postID)
    let remoteURL = try #require(URL(string: "https://video.twimg.com/detail-cv-video.mp4"))
    let (entries, delta) = makeThreadBatch(
      query: query, focalID: focalID, ancestors: [], focalText: "Focal post with inline video.",
      replyCount: 30, focalVideoURL: remoteURL)

    let seenStore = try SeenStore(persistence: try await PersistenceActor.open(inMemory: true))
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ScriptedDetailSource([.succeed(entries, delta)]))
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.mediaAutoplay, value: MediaAutoplay.always.rawValue)
    await preferences.flush()

    let pool = InlinePlaybackPool()
    #if DEBUG
      pool.debugProbeSink = DebugProbeSink(playbackURL: { _ in clipURL })
    #endif
    let model = TimelinePageModel()

    let (window, host, prevKey) = try mountWindow(
      NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: DetailCollectionImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          seen: seenStore, model: model
        )
      }
      .transformEnvironment(\.readingServices) {
        $0.preferences = preferences
        $0.inlinePlaybackPool = pool
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    // Wait for the focal video cell to mount and start its inline player via manual tap (immediate,
    // well below the 1-second exposure dwell threshold).
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host.view),
        let focalCell = cv.cellForItem(at: IndexPath(item: 0, section: 0))
      else { return false }
      return !self.findControls(in: focalCell, id: "inline-media-play").isEmpty
    }
    let cv = try #require(findCollectionView(in: host.view))
    let focalCell = try #require(cv.cellForItem(at: IndexPath(item: 0, section: 0)))
    let playButton = try #require(findControls(in: focalCell, id: "inline-media-play").first)
    playButton.sendActions(for: .touchUpInside)

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return pool.selected != nil
        && self.findPlayerLayers(in: focalCell.layer).contains { $0.player != nil }
    }

    // Immediately scroll far down so cell 0 leaves the viewport (`didEndDisplaying`) before 1.0s.
    let farY = max(0, cv.contentSize.height - cv.bounds.height)
    cv.setContentOffset(CGPoint(x: 0, y: farY), animated: false)
    cv.layoutIfNeeded()
    try await nextNativeFrame()

    // Inline player must be released from the pool immediately on offscreen transition.
    #expect(pool.selected == nil)
    #expect(findPlayerLayers(in: cv.layer).allSatisfy { $0.player == nil })

    // Wait past the 1-second exposure minimum duration: because exposure ended deterministically
    // when cell 0 scrolled offscreen, focalID must NOT be falsely recorded as observed.
    try await Task.sleep(for: .milliseconds(1200))
    await model.exposure?.finish()?.value
    let seenPostIDs = try await seenStore.snapshot(owner: owner).occurrences.map(\.identity.post)
    #expect(!seenPostIDs.contains(focalID))
  }

  // MARK: - 8. Top Status Bar Does Not Cover First Row

  @Test(.timeLimit(.minutes(1)))
  func topStatusBarKeepsFirstRowClearWithoutOverlap() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let focalID = PostIdentity(postID: "cv-status-focal")
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: focalID.postID)
    let (entries, delta) = makeThreadBatch(
      query: query, focalID: focalID, ancestors: [], focalText: "Status bar clearance focal post.",
      replyCount: 10)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ScriptedDetailSource([
        .succeed(entries, delta), .fail(URLError(.notConnectedToInternet)),
      ]))
    let model = TimelinePageModel()

    let (window, host, prevKey) = try mountWindow(
      NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: DetailCollectionImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          model: model
        )
        .navigationTitle("Post")
        .navigationBarTitleDisplayMode(.inline)
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    // 1. Wait for initial online load (no status bar).
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host.view) else { return false }
      return model.rows.count == 11 && cv.cellForItem(at: IndexPath(item: 0, section: 0)) != nil
    }
    try await nextNativeFrame()

    let cv = try #require(findCollectionView(in: host.view))
    let controller = try #require(cv.delegate as? TimelineCollectionViewController)
    let baselineTopInset = cv.adjustedContentInset.top
    let baselineFirstCell = try #require(cv.cellForItem(at: IndexPath(item: 0, section: 0)))
    let baselineFirstCellMinY = baselineFirstCell.convert(baselineFirstCell.bounds, to: window).minY
    #expect(controller.additionalSafeAreaInsets.top == 0)

    // 2. Trigger an offline refresh failure -> top status bar appears and pushes first row down.
    model.load(.refresh)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return controller.additionalSafeAreaInsets.top > 20
        && cv.adjustedContentInset.top >= baselineTopInset + controller.additionalSafeAreaInsets.top
          - 1.5
    }
    try await nextNativeFrame()

    let firstCell = try #require(cv.cellForItem(at: IndexPath(item: 0, section: 0)))
    let firstCellMinY = firstCell.convert(firstCell.bounds, to: window).minY
    let statusInset = controller.additionalSafeAreaInsets.top
    #expect(statusInset > 20)
    #expect(
      cv.adjustedContentInset.top >= baselineTopInset + statusInset - 1.5,
      "adjustedContentInset.top (\(cv.adjustedContentInset.top)) did not absorb statusInset (\(statusInset))"
    )
    #expect(
      firstCellMinY >= baselineFirstCellMinY + statusInset - 1.5,
      "First row (\(firstCellMinY)) did not clear top status bar (+ \(statusInset) over \(baselineFirstCellMinY))"
    )
    if let statusFrame = findAccessibilityFrame(withID: "timeline-reading-status", in: host.view) {
      let firstCellScreenMinY = firstCell.convert(firstCell.bounds, to: nil).minY
      #expect(
        firstCellScreenMinY >= statusFrame.maxY - 1.5,
        "First row (\(firstCellScreenMinY)) overlapped status bar (\(statusFrame.maxY))")
    }
  }

  // MARK: - 9. Page Disposal Releases Both Collection Controller & Model

  @Test(.timeLimit(.minutes(1)))
  func dismissingDetailPageReleasesCollectionControllerAndModel() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let focalID = PostIdentity(postID: "cv-deinit-focal")
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: focalID.postID)
    let (entries, delta) = makeThreadBatch(
      query: query, focalID: focalID, ancestors: [], focalText: "Deinit verification focal.",
      replyCount: 5)
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root),
      source: ScriptedDetailSource([.succeed(entries, delta)]))

    let (window, host, prevKey) = try mountWindow(AnyView(EmptyView()))
    defer {
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    weak var weakModel: TimelinePageModel?
    weak var weakController: TimelineCollectionViewController?

    do {
      let model = TimelinePageModel()
      weakModel = model
      host.rootView = AnyView(
        NavigationStack {
          TimelinePageView(
            query: query, account: owner, reader: reader, images: DetailCollectionImages(),
            environment: MediaEnvironment(
              isExpensive: false, isConstrained: false, isLowPower: false),
            model: model)
        }
        .environment(\.scenePhase, .active)
        .environment(\.timelinePageVisible, true))

      try await waitForNativeFrame {
        host.view.layoutIfNeeded()
        return model.rows.count == 6 && self.findCollectionView(in: host.view) != nil
      }
      let cv = try #require(findCollectionView(in: host.view))
      weakController = cv.delegate as? TimelineCollectionViewController
      #expect(weakController != nil)
      #expect(await store.bindingCount == 1)

      host.rootView = AnyView(EmptyView())
      host.view.layoutIfNeeded()
    }

    try await waitForNativeFrame {
      weakModel == nil && weakController == nil
    }
    for _ in 0..<60 where await store.bindingCount > 0 {
      try await nextNativeFrame()
    }
    #expect(weakModel == nil)
    #expect(weakController == nil)
    #expect(await store.bindingCount == 0)
  }
}
