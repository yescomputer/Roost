import CoreGraphics
import Foundation
import RoostIdentity
import RoostMedia
import Testing

@testable import RoostUI

private actor AvatarLoader: ImageLoading {
  private let starts = AsyncStream<ImageRequest>.makeStream(bufferingPolicy: .bufferingNewest(10))
  private var pending: [CheckedContinuation<LoadedImage, any Error>] = []
  func started() -> AsyncStream<ImageRequest> { starts.stream }
  func loads() -> Int { pending.count }
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    try await withCheckedThrowingContinuation {
      pending.append($0)
      starts.continuation.yield(request)
    }
  }
  func complete(_ index: Int, with image: LoadedImage) { pending[index].resume(returning: image) }
  func fail(_ index: Int, with error: any Error) { pending[index].resume(throwing: error) }
}

@MainActor
struct AccountAvatarModelTests {
  @Test(.timeLimit(.minutes(1)))
  func returningToTheAccountRetriesTheSameURLAfterATransientFailure() async throws {
    let loader = AvatarLoader()
    var starts = await loader.started().makeAsyncIterator()
    let model = AccountAvatarModel()
    model.show(try url("first"), owner: first, loader: loader, environment: environment, scale: 2)
    _ = await starts.next()
    await loader.fail(0, with: URLError(.secureConnectionFailed))
    for _ in 0..<100 { await Task.yield() }
    model.retryIfMissing()
    let retry = try #require(await starts.next())
    #expect(retry.access == .account(first))
    model.retryIfMissing()
    await loader.complete(1, with: try loaded(try source()))
    await waitForPicture(model, present: true)
    #expect(model.picture != nil)
    #expect(await loader.loads() == 2)
    model.retryIfMissing()
    model.clear()
    model.retryIfMissing()
    #expect(await loader.loads() == 2)
  }
  @Test(.timeLimit(.minutes(1)))
  func cancellationOfSharedWorkDoesNotStrandTheAccountAvatar() async throws {
    let loader = AvatarLoader()
    var starts = await loader.started().makeAsyncIterator()
    let model = AccountAvatarModel()
    model.show(try url("first"), owner: first, loader: loader, environment: environment, scale: 2)
    _ = await starts.next()
    await loader.fail(0, with: CancellationError())
    _ = await starts.next()
    await loader.complete(1, with: try loaded(try source()))
    await waitForPicture(model, present: true)
    #expect(model.picture != nil)
    #expect(await loader.loads() == 2)
    model.clear()
  }
  private let first = AccountRef(id: AccountID(userID: "fixture-a"), sessionGeneration: 1)
  private let second = AccountRef(id: AccountID(userID: "fixture-b"), sessionGeneration: 1)
  private let environment = MediaEnvironment(
    isExpensive: false, isConstrained: false, isLowPower: false)

  /// An opaque image, wider than tall, in one colour.
  private func source(width: Int = 8, height: Int = 4) throws -> CGImage {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(context.makeImage())
  }
  private func loaded(_ image: CGImage) throws -> LoadedImage {
    LoadedImage(
      decoded: try DecodedImage(
        image: image, sourceWidth: image.width, sourceHeight: image.height,
        requestedMaximumDimension: max(image.width, image.height)),
      candidate: ImageCandidate(
        url: try #require(URL(string: "https://example.invalid/avatar")), quality: .small),
      source: .network)
  }
  private func url(_ name: String) throws -> URL {
    try #require(URL(string: "https://pbs.twimg.com/profile_images/1/\(name)_normal.jpg"))
  }
  private func alpha(_ image: CGImage, x: Int, y: Int) throws -> UInt8 {
    let data = try #require(image.dataProvider?.data as Data?)
    return data[y * image.bytesPerRow + x * image.bitsPerPixel / 8 + 3]
  }
  private func waitForPicture(_ model: AccountAvatarModel, present: Bool) async {
    var tries = 0
    while (model.picture != nil) != present, tries < 1_000 {
      tries += 1
      await Task.yield()
    }
  }

  @Test func pictureFillsACircleAndIsTransparentOutsideIt() throws {
    let circle = try #require(AccountAvatarModel.circle(try source(), pixels: 40))
    #expect(circle.width == 40 && circle.height == 40)
    #expect(try alpha(circle, x: 20, y: 20) == 255)
    // The longer side is cropped, so the circle is filled edge to edge across both axes.
    #expect(try alpha(circle, x: 20, y: 1) == 255)
    #expect(try alpha(circle, x: 1, y: 20) == 255)
    for (x, y) in [(0, 0), (39, 0), (0, 39), (39, 39)] {
      #expect(try alpha(circle, x: x, y: y) == 0)
    }
  }

  @Test func pictureBelongsToItsAccountAndAddress() async throws {
    let loader = AvatarLoader()
    var starts = await loader.started().makeAsyncIterator()
    let model = AccountAvatarModel()
    model.show(
      try url("first"), owner: first, loader: loader, environment: environment, scale: 2)
    let request = try #require(await starts.next())
    #expect(request.access == .account(first))
    #expect(request.maximumDimension == Int(AccountAvatarModel.diameter * 2))
    // The same account and address do not load again.
    model.show(
      try url("first"), owner: first, loader: loader, environment: environment, scale: 2)
    await loader.complete(0, with: try loaded(try source()))
    await waitForPicture(model, present: true)
    let picture = try #require(model.picture)
    #expect(picture.width == request.maximumDimension)

    // A new address keeps the picture shown while it loads.
    model.show(
      try url("changed"), owner: first, loader: loader, environment: environment, scale: 2)
    _ = await starts.next()
    #expect(model.picture != nil)

    // Another account shows none of it, and the first account's late load is dropped.
    model.show(
      try url("second"), owner: second, loader: loader, environment: environment, scale: 2)
    #expect(model.picture == nil)
    _ = await starts.next()
    await loader.complete(1, with: try loaded(try source()))
    for _ in 0..<50 { await Task.yield() }
    #expect(model.picture == nil)
    await loader.complete(2, with: try loaded(try source(width: 4, height: 8)))
    await waitForPicture(model, present: true)
    #expect(model.picture != nil)

    // Without an address the account has no picture.
    model.show(nil, owner: second, loader: loader, environment: environment, scale: 2)
    #expect(model.picture == nil)
  }

  @Test func pictureMissingForWantOfANetworkPathLoadsOnceAPathReturns() async throws {
    let loader = AvatarLoader()
    var starts = await loader.started().makeAsyncIterator()
    let model = AccountAvatarModel()
    model.show(
      try url("first"), owner: first, loader: loader, environment: environment, scale: 3)
    _ = await starts.next()
    await loader.fail(0, with: URLError(.notConnectedToInternet))
    for _ in 0..<50 { await Task.yield() }
    #expect(model.picture == nil)
    // Without a usable path nothing is asked for.
    model.networkPath(NetworkPathState(generation: 1, isSatisfied: false))
    model.networkPath(NetworkPathState(generation: 2, isSatisfied: true))
    _ = await starts.next()
    await loader.complete(1, with: try loaded(try source()))
    await waitForPicture(model, present: true)
    #expect(model.picture?.width == Int(AccountAvatarModel.diameter * 3))
    // A loaded picture does not load again on a later path.
    model.networkPath(NetworkPathState(generation: 3, isSatisfied: true))
    for _ in 0..<50 { await Task.yield() }
    #expect(await loader.loads() == 2)
    model.clear()
    #expect(model.picture == nil)
  }
}
