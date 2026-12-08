import CoreGraphics
import Foundation
import Observation
import RoostIdentity
import RoostMedia
import RoostUI
import Testing

private enum PresentationTestError: Error { case network }
private actor ControlledImageLoader: ImageLoading {
  private let starts = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(10))
  private var pending: [Int: CheckedContinuation<LoadedImage, any Error>] = [:]
  private var count = 0
  private let cached: LoadedImage?
  init(cached: LoadedImage? = nil) { self.cached = cached }
  func started() -> AsyncStream<Int> { starts.stream }
  func preview(_ request: ImageRequest) -> LoadedImage? { cached }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    count += 1
    let index = count
    return try await withCheckedThrowingContinuation {
      pending[index] = $0
      starts.continuation.yield(index)
    }
  }
  func complete(_ index: Int, with image: LoadedImage) {
    pending.removeValue(forKey: index)?.resume(returning: image)
  }
  func fail(_ index: Int, with error: any Error = PresentationTestError.network) {
    pending.removeValue(forKey: index)?.resume(throwing: error)
  }
}

struct ImagePresentationTests {
  @Test(.timeLimit(.minutes(1))) @MainActor
  func sharedCancellationRetriesOnceWhileTheVisibleConsumerIsStillActive() async throws {
    let loader = ControlledImageLoader()
    let starts = await loader.started()
    let model = ImagePresentation()
    let request = try request("current")
    model.start(request, using: loader)
    for await index in starts where index == 1 { break }
    await loader.fail(1, with: CancellationError())
    for await index in starts where index == 2 { break }
    #expect(model.phase == .loading && model.owns(request, loader: loader))
    await loader.complete(2, with: try image("current"))
    try await waitForPhase(.loaded, model: model)
    #expect(model.image?.candidate.url.lastPathComponent == "current")
    model.start(request, using: loader)
    for await index in starts where index == 3 { break }
    await loader.fail(3, with: URLError(.cancelled))
    for await index in starts where index == 4 { break }
    await loader.fail(4, with: CancellationError())
    try await waitForPhase(.failed, model: model)
    #expect(!model.failedWithoutPath)
    model.cancel()
  }
  private func image(_ id: String) throws -> LoadedImage {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let decoded = try DecodedImage(
      image: #require(context.makeImage()), sourceWidth: 2, sourceHeight: 2,
      requestedMaximumDimension: 2)
    return LoadedImage(
      decoded: decoded,
      candidate: ImageCandidate(
        url: try #require(URL(string: "https://example.invalid/" + id)), quality: .small),
      source: .network)
  }
  private func request(_ id: String) throws -> ImageRequest {
    ImageRequest(
      resource: try ImageVariantResolver.resolve(
        #require(URL(string: "https://example.invalid/" + id))),
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
      maximumDimension: 2)
  }
  @MainActor private func waitForPhase(_ phase: ImagePresentationPhase, model: ImagePresentation)
    async throws
  {
    while model.phase != phase {
      try Task.checkCancellation()
      let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
      withObservationTracking {
        _ = model.phase
      } onChange: {
        pair.continuation.yield(())
        pair.continuation.finish()
      }
      for await _ in pair.stream { break }
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func test_PLATFORM_05_reusedPresentationRejectsPreviousImage() async throws {
    let loader = ControlledImageLoader()
    let starts = await loader.started()
    let model = ImagePresentation()
    model.start(try request("old"), using: loader)
    for await index in starts where index == 1 { break }
    #expect(!model.owns(try request("new"), loader: loader))
    model.start(try request("new"), using: loader)
    for await index in starts where index == 2 { break }
    let current = try image("new")
    await loader.complete(2, with: current)
    try await waitForPhase(.loaded, model: model)
    await loader.complete(1, with: try image("old"))
    await Task.yield()
    #expect(model.image?.candidate.url == current.candidate.url)
    #expect(model.phase == .loaded)
  }

  /// A new quality or size of the picture already shown keeps its pixels until the new ones
  /// arrive, and leaving the screen stops the request without dropping a loaded image.
  @Test(.timeLimit(.minutes(1))) @MainActor
  func anUpgradeOfTheSamePictureKeepsItsPixelsAndSuspendingKeepsALoadedImage() async throws {
    let loader = ControlledImageLoader()
    let starts = await loader.started()
    let model = ImagePresentation()
    let small = try request("same")
    model.start(small, using: loader)
    for await index in starts where index == 1 { break }
    let shown = try image("same")
    await loader.complete(1, with: shown)
    try await waitForPhase(.loaded, model: model)
    let larger = ImageRequest(
      resource: small.resource,
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
      maximumDimension: 64)
    #expect(!model.owns(larger, loader: loader) && model.displays(larger, loader: loader))
    model.start(larger, using: loader)
    for await index in starts where index == 2 { break }
    #expect(model.phase == .loading && model.image?.candidate.url == shown.candidate.url)
    model.suspend()
    #expect(model.image?.candidate.url == shown.candidate.url)
    #expect(!model.displays(try request("other"), loader: loader))
    model.cancel()
    #expect(model.image == nil)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func test_PLATFORM_05_disappearanceAndDeallocationReleaseViewState() async throws {
    let loader = ControlledImageLoader()
    let starts = await loader.started()
    var model: ImagePresentation? = ImagePresentation()
    weak let reference = model
    model?.start(try request("image"), using: loader)
    for await index in starts where index == 1 { break }
    model?.cancel()
    #expect(model?.image == nil)
    #expect(model?.phase == .idle)
    model = nil
    #expect(reference == nil)
    await loader.complete(1, with: try image("late"))
    await Task.yield()
    #expect(reference == nil)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func failedFinalRequestKeepsPreviewAndRetryCanReplaceIt() async throws {
    let preview = try image("preview")
    let loader = ControlledImageLoader(cached: preview)
    let starts = await loader.started()
    let model = ImagePresentation()
    model.start(try request("final"), using: loader)
    for await index in starts where index == 1 { break }
    #expect(model.image?.candidate.url == preview.candidate.url)
    await loader.fail(1)
    try await waitForPhase(.failed, model: model)
    #expect(model.image?.candidate.url == preview.candidate.url)
    model.start(try request("final"), using: loader)
    for await index in starts where index == 2 { break }
    let final = try image("final")
    await loader.complete(2, with: final)
    try await waitForPhase(.loaded, model: model)
    #expect(model.image?.candidate.url == final.candidate.url)
    model.cancel()
    #expect(model.image == nil)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func onlyImagesThatFoundNoNetworkPathWaitForOne() async throws {
    let loader = ControlledImageLoader()
    let starts = await loader.started()
    let model = ImagePresentation()
    var index = 0
    for (error, withoutPath) in [
      (URLError(.notConnectedToInternet) as any Error, true), (URLError(.dnsLookupFailed), true),
      (URLError(.timedOut), false), (ImageLoadError.http(404), false),
      (PresentationTestError.network, false),
    ] {
      index += 1
      model.start(try request("image-\(index)"), using: loader)
      for await started in starts where started == index { break }
      #expect(!model.failedWithoutPath)
      await loader.fail(index, with: error)
      try await waitForPhase(.failed, model: model)
      #expect(model.failedWithoutPath == withoutPath)
    }
    model.cancel()
    #expect(!model.failedWithoutPath)
  }
}
