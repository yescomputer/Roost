import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

@MainActor @Observable private final class SeededPostHarnessState {
  var showPost = false
}

private struct SeededPostHarnessView: View {
  let state: SeededPostHarnessState
  let row: PostRowModel
  let images: RecordingImages
  let containerWidth: CGFloat
  let provideContainerWidth: Bool
  let probeSink: DebugProbeSink

  var body: some View {
    ScrollView {
      if state.showPost {
        TimelinePostView(
          post: row, images: images,
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          openMedia: { _, _ in }
        )
        .padding(.horizontal, ReadingStyle.pageInset)
        .frame(maxWidth: ReadingStyle.readingWidth, alignment: .leading)
        .frame(maxWidth: .infinity)
      } else {
        Color.clear.frame(height: 1)
      }
    }
    .frame(width: containerWidth)
    .transformEnvironment(\.postContext) {
      $0.timelineContainerWidth = provideContainerWidth ? containerWidth : nil
    }
    .transformEnvironment(\.readingDiagnostics) { $0.debugProbeSink = probeSink }
  }
}

private actor RecordingImages: ImageLoading {
  let events = TestEvents<Int>()
  private(set) var dimensions: [Int] = []
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage {
    dimensions.append(request.maximumDimension)
    events.send(request.maximumDimension)
    throw ImageLoadError.unavailable
  }
}

@Suite(.serialized) @MainActor struct TimelineMediaRequestTests {
  /// A row decodes its media once at its measured size, and small width changes (iPad window
  /// resizing, split view) keep that request instead of decoding again on every frame.
  @Test(.timeLimit(.minutes(1))) func mediaIsRequestedOnceAcrossSmallWidthChanges() async throws {
    let images = RecordingImages()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: post(images))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }
    _ = try await images.events.next()
    for _ in 0..<10 { try await nextNativeFrame() }
    let requested = await images.dimensions
    #expect(requested.count == 1, "requested \(requested)")

    let width = window.bounds.width
    for inset in [4.0, 8.0, 12.0, 4.0] {
      window.frame.size.width = width - inset
      for _ in 0..<3 { try await nextNativeFrame() }
    }
    let resized = await images.dimensions
    #expect(resized.count == 1, "requested \(resized)")
  }

  /// With the page's container width in the environment, a media post starts at its measured
  /// content column width and does not write back state for a second body pass.
  @Test(.timeLimit(.minutes(1))) func mediaPostWithContainerWidthEvaluatesOnceAtFinalColumnWidth()
    async throws
  {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let containerWidth: CGFloat = 393
    let expectedColumnWidth = TimelinePostView.estimatedContentWidth(
      containerWidth: containerWidth, hasAvatarColumn: true, density: .comfortable)
    #expect(expectedColumnWidth == 305)

    let owner = AccountRef(id: AccountID(userID: "local-reader"), sessionGeneration: 1)
    let author = UserRowModel(
      id: UserIdentity(userID: "author-1"), name: "Author", username: "author", avatar: nil,
      bio: nil, followers: nil, following: nil, available: true)
    let media = Media(
      id: .remote("fixture-seeded"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/fixture-seeded.jpg"), alt: nil,
      width: 1200, height: 800, durationMilliseconds: nil, variants: [])
    let row = PostRowModel(
      id: PostIdentity(postID: "media-seeded"), owner: owner, revision: 1,
      author: author, text: AttributedString("A photo with an author column"), createdAt: nil,
      counts: [:], media: [media], quote: nil, repostedBy: nil, article: nil,
      available: true)

    func measurePasses(provideContainerWidth: Bool) async throws -> (
      passes: Int, dimensions: [Int], scale: CGFloat
    ) {
      let window = UIWindow(windowScene: scene)
      defer {
        window.isHidden = true
        window.rootViewController = nil
        previousKey?.makeKey()
      }
      let images = RecordingImages()
      let state = SeededPostHarnessState()
      var passes = 0
      let probeSink = DebugProbeSink(viewStackDepth: { surface, _ in
        if surface == "TimelinePostView.postContent" { passes += 1 }
      })
      let host = UIHostingController(
        rootView: SeededPostHarnessView(
          state: state, row: row, images: images, containerWidth: containerWidth,
          provideContainerWidth: provideContainerWidth, probeSink: probeSink))
      window.rootViewController = host
      window.makeKeyAndVisible()
      for _ in 0..<3 { try await nextNativeFrame() }
      state.showPost = true
      _ = try await images.events.next()
      for _ in 0..<10 { try await nextNativeFrame() }
      return (passes, await images.dimensions, host.traitCollection.displayScale)
    }

    let seeded = try await measurePasses(provideContainerWidth: true)
    let expectedDimension = ImageRequest.displayDimension(expectedColumnWidth * seeded.scale)
    #expect(seeded.dimensions == [expectedDimension], "requested \(seeded.dimensions)")
    #expect(seeded.passes == 1, "expected 1 seeded postContent pass, got \(seeded.passes)")

    let fallback = try await measurePasses(provideContainerWidth: false)
    #expect(fallback.dimensions.last == expectedDimension, "fallback \(fallback.dimensions)")
    #expect(
      fallback.passes > seeded.passes,
      "expected fallback without container width (\(fallback.passes)) to exceed seeded (\(seeded.passes))"
    )
  }

  private func post(_ images: RecordingImages) -> some View {
    let owner = AccountRef(id: AccountID(userID: "local-reader"), sessionGeneration: 1)
    let media = Media(
      id: .remote("fixture"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/fixture.jpg"), alt: nil,
      width: 1200, height: 800, durationMilliseconds: nil, variants: [])
    let row = PostRowModel(
      id: PostIdentity(postID: "media"), owner: owner, revision: 1,
      author: nil, text: AttributedString("A photo"), createdAt: nil,
      counts: [:], media: [media], quote: nil, repostedBy: nil, article: nil,
      available: true)
    return ScrollView {
      TimelinePostView(
        post: row, images: images,
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        openMedia: { _, _ in })
    }
  }
}
