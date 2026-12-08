import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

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
