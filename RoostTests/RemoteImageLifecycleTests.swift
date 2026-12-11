import CoreGraphics
import Foundation
import Observation
import RoostAppleBridges
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPlatform
import RoostProtocol
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

private actor NavigationImageLoader: ImageLoading {
  enum Event: Sendable, Equatable {
    case started(Int)
    case cancelled(Int)
  }
  nonisolated let events = TestEvents<Event>()
  private var pending: [Int: CheckedContinuation<LoadedImage, any Error>] = [:]
  private(set) var starts = 0
  private(set) var cancellations: Set<Int> = []
  private let cached: LoadedImage?
  init(cached: LoadedImage? = nil) { self.cached = cached }
  func preview(_ request: ImageRequest) -> LoadedImage? { cached }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    starts += 1
    let index = starts
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        pending[index] = $0
        events.send(.started(index))
      }
    } onCancel: {
      Task { await self.cancelled(index) }
    }
  }
  private func cancelled(_ index: Int) {
    cancellations.insert(index)
    events.send(.cancelled(index))
  }
  // Deliberately finish after cancellation, like an uncancellable decoder or late transport.
  func complete(_ index: Int, image: LoadedImage) {
    pending.removeValue(forKey: index)?.resume(returning: image)
  }
  func fail(_ index: Int, error: any Error) {
    pending.removeValue(forKey: index)?.resume(throwing: error)
  }
  func finish() {
    let remaining = pending.values
    pending.removeAll()
    for continuation in remaining { continuation.resume(throwing: CancellationError()) }
  }
}

@MainActor @Observable private final class FormImageState {
  var visible = false
  var frame = CGRect.zero
}

private struct FormImageHost: View {
  let state: FormImageState
  let request: ImageRequest
  let loader: NavigationImageLoader
  var body: some View {
    NavigationStack {
      Form {
        if state.visible {
          Section {
            RemoteImage(request: request, loader: loader, avatarDiameter: 72)
              .onGeometryChange(for: CGRect.self) {
                $0.frame(in: .global)
              } action: {
                state.frame = $0
              }
            Button("Edit avatar") {}
            Button("Edit banner") {}
          }
        }
        Section("Name") { Text("Synthetic profile") }
      }.navigationTitle("Edit profile")
    }
  }
}

private actor PreviewProfileEditor: OwnProfileEditing {
  let imagesAvailable = true
  private(set) var reads = 0
  func pending(owner: AccountRef) -> ProfileEditReceipt? { nil }
  func read(username: String, owner: AccountRef) -> OwnProfileSnapshot {
    reads += 1
    return OwnProfileSnapshot(
      owner: owner, username: username,
      fields: OwnProfileFields(name: "Synthetic profile", bio: "", location: "", website: ""),
      birthdate: ProfileBirthdate(
        day: 1, month: 1, year: 1990, visibility: "self", yearVisibility: "self"),
      avatar: "https://example.invalid/image", banner: "",
      patch: UserPatch(id: UserIdentity(userID: owner.id.userID), fetchedAt: Date()))
  }
  func save(_ fields: OwnProfileFields, baseline: OwnProfileSnapshot) throws -> ProfileEditResult {
    throw ProfileEditingError.unavailable
  }
  func useCurrent(username: String, owner: AccountRef) -> OwnProfileSnapshot {
    read(username: username, owner: owner)
  }
}

private struct ScriptedNetworkPaths: NetworkPathObserving {
  let stream: AsyncStream<NetworkPathReading>
  func readings() -> AsyncStream<NetworkPathReading> { stream }
}

@MainActor private final class BodyEvaluationCounter {
  var shell = 0
  var narrowPage = 0
}

private struct NetworkPathNarrowObserverHost: View {
  let network: NetworkStatus
  let pageModel: TimelinePageModel
  let request: ImageRequest
  let loader: NavigationImageLoader
  let counter: BodyEvaluationCounter

  var body: some View {
    let _ = { counter.shell += 1 }()
    VStack {
      RemoteImage(request: request, loader: loader)
        .frame(width: 80, height: 80)
      NarrowPagePathReader(model: pageModel, counter: counter)
    }
    .modifier(NetworkPathEnvironmentModifier(network: network))
  }
}

private struct NarrowPagePathReader: View {
  let model: TimelinePageModel
  let counter: BodyEvaluationCounter
  @Environment(\.networkPath.isSatisfied) private var networkSatisfied

  var body: some View {
    let _ = { counter.narrowPage += 1 }()
    Text(networkSatisfied ? "online" : "offline")
      .modifier(TimelineNetworkPathSync(model: model, renderingID: model.renderingID))
  }
}

@MainActor @Suite(.serialized) struct RemoteImageLifecycleTests {
  private enum Failure: Error {
    case timedOut(String)
  }
  private func eventually(
    _ description: String, _ condition: @escaping @MainActor () async throws -> Bool
  ) async throws {
    do { try await waitForNativeFrame(timeout: .seconds(3), condition) } catch TestWaitFailure
      .timedOut
    { throw Failure.timedOut(description) }
  }
  private func image(red: CGFloat, blue: CGFloat) throws -> LoadedImage {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: red, green: 0, blue: blue, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
    return LoadedImage(
      decoded: try DecodedImage(
        image: #require(context.makeImage()), sourceWidth: 2, sourceHeight: 2,
        requestedMaximumDimension: 2),
      candidate: ImageCandidate(
        url: URL(string: "https://example.invalid/image")!, quality: .small),
      source: .network)
  }
  private func bluePixel(in view: UIView, at point: CGPoint? = nil) throws -> Bool {
    view.layoutIfNeeded()
    let snapshot = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
      view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
    }
    let point = point ?? CGPoint(x: view.bounds.midX, y: view.bounds.midY)
    guard let pixels = snapshot.cgImage,
      let center = pixels.cropping(
        to: CGRect(
          x: point.x * CGFloat(pixels.width) / view.bounds.width,
          y: point.y * CGFloat(pixels.height) / view.bounds.height, width: 1, height: 1))
    else { return false }
    var rgba = [UInt8](repeating: 0, count: 4)
    let sampled = rgba.withUnsafeMutableBytes { bytes -> Bool in
      guard
        let context = unsafe CGContext(
          data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return false }
      context.draw(center, in: CGRect(x: 0, y: 0, width: 1, height: 1))
      return true
    }
    // A color-space conversion can shift channel values; blue must still dominate red/green.
    // Blank/failed rendering cannot satisfy this, nor can the late red image.
    return sampled && Int(rgba[2]) > Int(rgba[0]) + 100
      && Int(rgba[2]) > Int(rgba[1]) + 100
  }

  @Test(.timeLimit(.minutes(1)))
  func navigationAwayCancelsTheActualViewAndLateImageCannotReplaceTheReopenedImage() async throws {
    let loader = NavigationImageLoader()
    let request = ImageRequest(
      resource: try ImageVariantResolver.resolve(URL(string: "https://example.invalid/image")!),
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
      maximumDimension: 2)
    let host = UIHostingController(
      rootView: RemoteImage(request: request, loader: loader)
        .frame(width: 200, height: 200))
    let navigation = UINavigationController(rootViewController: host)
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.rootViewController = navigation
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
      Task { await loader.finish() }
    }
    _ = try await loader.events.next(where: { $0 == .started(1) })
    navigation.pushViewController(UIViewController(), animated: false)
    _ = try await loader.events.next(where: { $0 == .cancelled(1) })
    #expect(navigation.viewControllers.contains { $0 === host })
    #expect(host.view.window == nil)
    navigation.popViewController(animated: false)
    _ = try await loader.events.next(where: { $0 == .started(2) })
    await loader.complete(2, image: try image(red: 0, blue: 1))
    do {
      try await eventually("new blue image rendered") { try bluePixel(in: window) }
    } catch {
      let snapshot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
      }
      Attachment.record(snapshot, named: "navigation-image-window")
      Attachment.record(
        "host bounds: \(host.view.bounds), window: \(window.bounds)", named: "view-bounds")
      throw error
    }
    var late: LoadedImage? = try image(red: 1, blue: 0)
    weak let latePixels = late?.decoded.image
    await loader.complete(1, image: try #require(late))
    late = nil
    try await eventually("late decoded pixels released") { latePixels == nil }
    #expect(try bluePixel(in: window))
    #expect(await loader.starts == 2)
    await loader.finish()
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func formImageKeepsItsPixelsWhenTheLoadingPlaceholderIsReplaced(cachedPreview: Bool) async throws
  {
    let blue = try image(red: 0, blue: 1)
    let loader = NavigationImageLoader(cached: cachedPreview ? blue : nil)
    let request = ImageRequest(
      resource: try ImageVariantResolver.resolve(URL(string: "https://example.invalid/image")!),
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
      maximumDimension: 2)
    let state = FormImageState()
    let host = UIHostingController(
      rootView: FormImageHost(state: state, request: request, loader: loader))
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
      Task { await loader.finish() }
    }
    try await nextNativeFrame()
    state.visible = true
    _ = try await loader.events.next(where: { $0 == .started(1) })
    await loader.complete(1, image: blue)
    try await eventually("loaded avatar rendered inside Form") {
      guard !state.frame.isEmpty else { return false }
      return try bluePixel(
        in: window, at: CGPoint(x: state.frame.midX, y: state.frame.midY))
    }
    // Observe several actual rendering callbacks, not just the brief frame before a row remount.
    for _ in 0..<3 { try await nextNativeFrame() }
    #expect(try bluePixel(in: window, at: CGPoint(x: state.frame.midX, y: state.frame.midY)))
    #expect(await loader.starts == 1)
    #expect(await loader.cancellations.isEmpty)
    await loader.finish()
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func profileEditorShowsLoadedAvatarPixels(cachedPreview: Bool) async throws {
    let blue = try image(red: 0, blue: 1)
    let loader = NavigationImageLoader(cached: cachedPreview ? blue : nil)
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-PROFILE"), sessionGeneration: 1)
    let editor = PreviewProfileEditor()
    let host = UIHostingController(
      rootView: ProfileEditorView(
        owner: owner, username: "synthetic", editor: editor, images: loader,
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
      ).tint(.orange))
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
      Task { await loader.finish() }
    }
    _ = try await loader.events.next(where: { $0 == .started(1) })
    await loader.complete(1, image: blue)
    do {
      try await eventually("actual profile editor displays blue avatar") {
        try bluePixelCount(in: window) > 1000
      }
      for _ in 0..<3 { try await nextNativeFrame() }
      #expect(try bluePixelCount(in: window) > 1000)
      #expect(await loader.starts == 1)
      #expect(await loader.cancellations.isEmpty)
      #expect(await editor.reads == 1)
    } catch {
      let snapshot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
      }
      Attachment.record(snapshot, named: "profile-editor-avatar")
      throw error
    }
    await loader.finish()
  }

  private func bluePixelCount(in view: UIView) throws -> Int {
    view.layoutIfNeeded()
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let snapshot = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
      view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
    }
    let pixels = try #require(snapshot.cgImage)
    var rgba = [UInt8](repeating: 0, count: pixels.width * pixels.height * 4)
    try rgba.withUnsafeMutableBytes { bytes in
      let context = try #require(
        unsafe CGContext(
          data: bytes.baseAddress, width: pixels.width, height: pixels.height,
          bitsPerComponent: 8, bytesPerRow: pixels.width * 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue))
      context.draw(pixels, in: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
    }
    // Color conversion changes absolute RGB values. The synthetic avatar is blue,
    // while all controls are tinted orange, so a large blue area proves rendered pixels.
    return stride(from: 0, to: rgba.count, by: 4).filter {
      Int(rgba[$0 + 2]) > Int(rgba[$0]) + 100
        && Int(rgba[$0 + 2]) > Int(rgba[$0 + 1]) + 100
    }.count
  }

  @Test(.timeLimit(.minutes(1)))
  func offlineImageFailureRetriesOnceOnSatisfiedPathWhileOtherFailuresWaitForUser() async throws {
    let (stream, continuation) = AsyncStream<NetworkPathReading>.makeStream()
    let network = NetworkStatus(paths: ScriptedNetworkPaths(stream: stream))
    continuation.yield(
      NetworkPathReading(isSatisfied: false, isExpensive: false, isConstrained: false))
    try await eventually("initial offline path") { network.path.generation == 1 }

    let offlineLoader = NavigationImageLoader()
    let otherErrorLoader = NavigationImageLoader()
    let request = ImageRequest(
      resource: try ImageVariantResolver.resolve(URL(string: "https://example.invalid/image")!),
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
      maximumDimension: 2)
    var offlinePhase: ImagePresentationPhase = .idle
    var otherPhase: ImagePresentationPhase = .idle
    let host = UIHostingController(
      rootView: VStack {
        RemoteImage(
          request: request, loader: offlineLoader,
          onPhaseChange: { offlinePhase = $0 }
        ).frame(width: 80, height: 80)
        RemoteImage(
          request: request, loader: otherErrorLoader,
          onPhaseChange: { otherPhase = $0 }
        ).frame(width: 80, height: 80)
      }
      .modifier(NetworkPathEnvironmentModifier(network: network)))
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      continuation.finish()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
      Task {
        await offlineLoader.finish()
        await otherErrorLoader.finish()
      }
    }

    _ = try await offlineLoader.events.next(where: { $0 == .started(1) })
    _ = try await otherErrorLoader.events.next(where: { $0 == .started(1) })
    await offlineLoader.fail(1, error: URLError(.notConnectedToInternet))
    await otherErrorLoader.fail(1, error: URLError(.badServerResponse))
    try await eventually("both images report failed phase") {
      offlinePhase == .failed && otherPhase == .failed
    }

    // Another unsatisfied path report must not retry either image.
    continuation.yield(
      NetworkPathReading(isSatisfied: false, isExpensive: false, isConstrained: false))
    try await eventually("second offline generation") { network.path.generation == 2 }
    for _ in 0..<2 { try await nextNativeFrame() }
    #expect(await offlineLoader.starts == 1)
    #expect(await otherErrorLoader.starts == 1)

    // Path recovery retries the offline-failed image once, leaving the non-offline failure alone.
    continuation.yield(
      NetworkPathReading(isSatisfied: true, isExpensive: false, isConstrained: false))
    try await eventually("satisfied generation") { network.path.generation == 3 }
    _ = try await offlineLoader.events.next(where: { $0 == .started(2) })
    await offlineLoader.complete(2, image: try image(red: 0, blue: 1))
    try await eventually("retried image loaded") { offlinePhase == .loaded }
    #expect(await otherErrorLoader.starts == 1)

    // A further satisfied path report must not re-trigger the loaded image or the non-offline one.
    continuation.yield(
      NetworkPathReading(isSatisfied: true, isExpensive: false, isConstrained: false))
    try await eventually("fourth generation") { network.path.generation == 4 }
    for _ in 0..<2 { try await nextNativeFrame() }
    #expect(await offlineLoader.starts == 2)
    #expect(await otherErrorLoader.starts == 1)
  }

  @Test(.timeLimit(.minutes(1)))
  func unchangedSatisfactionPathReportDoesNotInvalidateShellLoadedImageOrPageBody() async throws {
    let (stream, continuation) = AsyncStream<NetworkPathReading>.makeStream()
    let network = NetworkStatus(paths: ScriptedNetworkPaths(stream: stream))
    continuation.yield(
      NetworkPathReading(isSatisfied: true, isExpensive: false, isConstrained: false))
    try await eventually("initial satisfied path") { network.path.generation == 1 }

    let loader = NavigationImageLoader()
    let request = ImageRequest(
      resource: try ImageVariantResolver.resolve(URL(string: "https://example.invalid/image")!),
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
      maximumDimension: 2)

    // Structural check: RemoteImage does not hold an Environment<NetworkPathState> dependency.
    let remoteImage = RemoteImage(request: request, loader: loader)
    let hasNetworkPathEnvironment = Mirror(reflecting: remoteImage).children.contains {
      type(of: $0.value) == Environment<NetworkPathState>.self
    }
    #expect(!hasNetworkPathEnvironment)

    let pageModel = TimelinePageModel()
    let counter = BodyEvaluationCounter()
    let host = UIHostingController(
      rootView: NetworkPathNarrowObserverHost(
        network: network, pageModel: pageModel, request: request, loader: loader, counter: counter))
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      continuation.finish()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
      Task { await loader.finish() }
    }

    _ = try await loader.events.next(where: { $0 == .started(1) })
    await loader.complete(1, image: try image(red: 0, blue: 1))
    try await eventually("page model synced to generation 1") {
      pageModel.path == NetworkPathState(generation: 1, isSatisfied: true)
    }
    for _ in 0..<2 { try await nextNativeFrame() }
    let settledShellCount = counter.shell
    let settledNarrowPageCount = counter.narrowPage

    // Two path reports with unchanged isSatisfied must forward generation to TimelinePageModel
    // without re-evaluating the shell host or the narrow isSatisfied page body.
    continuation.yield(
      NetworkPathReading(isSatisfied: true, isExpensive: false, isConstrained: false))
    continuation.yield(
      NetworkPathReading(isSatisfied: true, isExpensive: false, isConstrained: false))
    try await eventually("page model received generation 3") {
      pageModel.path == NetworkPathState(generation: 3, isSatisfied: true)
    }
    for _ in 0..<2 { try await nextNativeFrame() }
    #expect(counter.shell == settledShellCount)
    #expect(counter.narrowPage == settledNarrowPageCount)
    #expect(await loader.starts == 1)

    // Changing isSatisfied does re-evaluate the narrow page reader, still without re-running shell.
    continuation.yield(
      NetworkPathReading(isSatisfied: false, isExpensive: false, isConstrained: false))
    try await eventually("narrow page observed offline transition") {
      counter.narrowPage > settledNarrowPageCount
        && pageModel.path == NetworkPathState(generation: 4, isSatisfied: false)
    }
    #expect(counter.shell == settledShellCount)
  }
}
