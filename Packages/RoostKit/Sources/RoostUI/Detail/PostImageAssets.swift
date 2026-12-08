import CoreGraphics
import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPlatform

nonisolated enum PostImageExportFailure: Error, Sendable, Equatable {
  case tooMuchContent, renderingFailed, encodingFailed, assetBudgetExceeded
  case visibilityRestricted, visibilityUnknown, visibilityReadFailed
  init(visibility: PostVisibilityReadError) {
    switch visibility {
    case .restricted: self = .visibilityRestricted
    case .unknown: self = .visibilityUnknown
    case .readFailed: self = .visibilityReadFailed
    }
  }
}
nonisolated enum PostImageAssetKey: Sendable, Hashable {
  case avatar(Int)
  case media(Int, Int)
  case card(Int)
  case choice(Int, Int)
}
nonisolated enum PostImageAsset: Sendable {
  case image(CGImage, stale: Bool)
  case missing
}
nonisolated struct PostImageAssets: Sendable {
  var values: [PostImageAssetKey: PostImageAsset] = [:]
  var hasStaleImages = false
  var needsReload = false
}
nonisolated struct PostImageExportLimits: Sendable, Equatable {
  let width: Double
  let scale: Double
  let maximumPixels: Int
  let maximumDimension: Int
  let maximumCharacters: Int
  let maximumAssetBytes: Int
  let maximumPNGBytes: Int
  init(
    width: Double = 540, scale: Double = 2, maximumPixels: Int = 12_000_000,
    maximumDimension: Int = 16_384, maximumCharacters: Int = 80_000,
    maximumAssetBytes: Int = 32 * 1_024 * 1_024, maximumPNGBytes: Int = 32 * 1_024 * 1_024
  ) {
    self.width = width
    self.scale = scale
    self.maximumPixels = maximumPixels
    self.maximumDimension = maximumDimension
    self.maximumCharacters = maximumCharacters
    self.maximumAssetBytes = maximumAssetBytes
    self.maximumPNGBytes = maximumPNGBytes
  }
  func validate(size: CGSize) throws {
    guard width.isFinite, width > 0, width <= 1_080, scale.isFinite, scale >= 1, scale <= 3,
      maximumPixels > 0, maximumPixels <= 12_000_000,
      maximumDimension > 0, maximumDimension <= 16_384,
      maximumCharacters > 0, maximumCharacters <= 80_000,
      maximumAssetBytes > 0, maximumAssetBytes <= 32 * 1_024 * 1_024,
      maximumPNGBytes > 0, maximumPNGBytes <= 32 * 1_024 * 1_024,
      size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0
    else { throw PostImageExportFailure.tooMuchContent }
    let pixelsWide = ceil(size.width * scale)
    let pixelsHigh = ceil(size.height * scale)
    guard pixelsWide <= Double(maximumDimension), pixelsHigh <= Double(maximumDimension),
      pixelsWide <= Double(maximumPixels) / pixelsHigh
    else { throw PostImageExportFailure.tooMuchContent }
  }
}

/// Resolve into bounded bitmaps, a few at a time. A missing asset gets an explicit placeholder;
/// cancellation or ownership loss stops the whole export, including a loader's late result.
/// Source visibility and ownership are checked once before any request and ownership once
/// more before the assets are returned; saving and sharing check the sources again.
nonisolated enum PostImageAssetPreparer {
  private struct Request: Sendable {
    let key: PostImageAssetKey
    let url: URL?
    let dimension: Int
  }
  private enum Outcome: Sendable {
    case image(CGImage, stale: Bool)
    case missing(needsReload: Bool)
  }
  private static let concurrentLoads = 4
  static func checkContent(
    _ snapshot: PostImageSnapshot, limits: PostImageExportLimits, includesTranslation: Bool
  ) throws {
    try limits.validate(size: CGSize(width: limits.width, height: 1))
    guard
      snapshot.characterCount(includesTranslation: includesTranslation)
        <= limits.maximumCharacters
    else {
      throw PostImageExportFailure.tooMuchContent
    }
  }
  static func prepare(
    _ snapshot: PostImageSnapshot, loader: any ImageLoading, environment: MediaEnvironment,
    limits: PostImageExportLimits, includesTranslation: Bool = true,
    validateSources: (@Sendable () async throws -> Void)? = nil
  ) async throws -> PostImageAssets {
    try await validateSources?()
    try checkContent(snapshot, limits: limits, includesTranslation: includesTranslation)
    let access = ImageAccess.account(snapshot.owner)
    try await loader.validateAccess(access)
    try Task.checkCancellation()
    var requests: [Request] = []
    for (level, content) in snapshot.contents.enumerated() where content.available {
      requests.append(Request(key: .avatar(level), url: content.author?.avatar, dimension: 128))
      requests += content.media.enumerated().map {
        Request(key: .media(level, $0.offset), url: $0.element.previewURL, dimension: 768)
      }
      if let card = content.card, content.hiddenMediaWarning == nil,
        content.author?.hasIdentityDetails == true, content.text != nil
      {
        if let poll = card.poll {
          requests += poll.choices.enumerated().map {
            Request(key: .choice(level, $0.offset), url: $0.element.image?.url, dimension: 384)
          }
        } else if card.image != nil {
          requests.append(Request(key: .card(level), url: card.image?.url, dimension: 768))
        }
      }
    }
    guard requests.count <= 20 else { throw PostImageExportFailure.tooMuchContent }
    var result = PostImageAssets()
    var used = 0
    let deadline = ContinuousClock.now.advanced(by: .seconds(120))
    try await withThrowingTaskGroup(of: (PostImageAssetKey, Outcome).self) { group in
      var pending = requests.makeIterator()
      func start(_ item: Request) {
        group.addTask {
          (
            item.key,
            try await load(
              item, loader: loader, access: access, environment: environment, deadline: deadline)
          )
        }
      }
      for _ in 0..<concurrentLoads {
        guard let item = pending.next() else { break }
        start(item)
      }
      while let (key, outcome) = try await group.next() {
        switch outcome {
        case .missing(let needsReload):
          result.values[key] = .missing
          result.needsReload = result.needsReload || needsReload
        case .image(let image, let stale):
          let cost = image.bytesPerRow * image.height
          guard cost <= limits.maximumAssetBytes - used
          else { throw PostImageExportFailure.assetBudgetExceeded }
          used += cost
          result.hasStaleImages = result.hasStaleImages || stale
          result.needsReload = result.needsReload || stale
          result.values[key] = .image(image, stale: stale)
        }
        if let item = pending.next() { start(item) }
      }
    }
    try Task.checkCancellation()
    try await loader.validateAccess(access)
    return result
  }
  private static func load(
    _ item: Request, loader: any ImageLoading, access: ImageAccess,
    environment: MediaEnvironment, deadline: ContinuousClock.Instant
  ) async throws -> Outcome {
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline, let url = item.url,
      let resource = try? ImageVariantResolver.resolve(url)
    else { return .missing(needsReload: item.url != nil) }
    let loaded: LoadedImage
    let request = ImageRequest(
      resource: resource, access: access, preference: .explicit(.large),
      environment: environment, maximumDimension: item.dimension)
    do {
      loaded = try await loader.load(request)
    } catch {
      try Task.checkCancellation()
      guard ApplicationErrors.awaitsNetworkPath(error),
        let cached = try? await loader.preview(request)
      else { return .missing(needsReload: true) }
      loaded = cached
    }
    try Task.checkCancellation()
    // ImageLoader may reuse a larger in-memory decoding from the gallery. Resize that
    // existing bitmap locally instead of rejecting valid content or requesting it again.
    let image = try await bounded(loaded.decoded.image, maximumDimension: item.dimension)
    try Task.checkCancellation()
    return .image(image, stale: loaded.isStale)
  }

  @concurrent private static func bounded(_ image: CGImage, maximumDimension: Int) async throws
    -> CGImage
  {
    try Task.checkCancellation()
    guard image.width > 0, image.height > 0, image.width <= 4_096, image.height <= 4_096 else {
      throw PostImageExportFailure.assetBudgetExceeded
    }
    guard max(image.width, image.height) > maximumDimension else { return image }
    let factor = Double(maximumDimension) / Double(max(image.width, image.height))
    let width = max(1, Int(Double(image.width) * factor))
    let height = max(1, Int(Double(image.height) * factor))
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = unsafe CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw PostImageExportFailure.assetBudgetExceeded }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    try Task.checkCancellation()
    guard let result = context.makeImage() else { throw PostImageExportFailure.assetBudgetExceeded }
    return result
  }
}
