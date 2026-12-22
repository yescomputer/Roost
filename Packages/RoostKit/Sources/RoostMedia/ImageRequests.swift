public import Foundation
public import RoostIdentity
public import RoostNetworking

public enum ImageAccess: Sendable, Hashable {
  case publicResource
  case account(AccountRef)
}
public enum MediaCacheScope: Sendable, Hashable {
  case publicResource
  case account(AccountID)
}
public struct MediaByteKey: Sendable, Hashable {
  public let scope: MediaCacheScope
  public let resource: String
  public let variant: String
  public init(scope: MediaCacheScope, resource: String, variant: String) {
    self.scope = scope
    self.resource = resource
    self.variant = variant
  }
  /// Length framing prevents ambiguous concatenation; persistent indexes contain only this digest.
  public var digest: String { Self.hash([namespace, resource, variant]) }
  public var namespace: String {
    switch scope {
    case .publicResource: "public"
    case .account(let id): id.storageKey
    }
  }
  public var namespaceDigest: String { Self.hash([namespace]) }
  private static func hash(_ values: [String]) -> String {
    var data = Data()
    for value in values {
      data.append(contentsOf: String(value.utf8.count).utf8)
      data.append(58)
      data.append(contentsOf: value.utf8)
    }
    return data.sha256Hex
  }
}
public struct MediaCachedBytes: Sendable {
  public let data: Data
  public let expiresAt: Date
  public init(data: Data, expiresAt: Date) {
    self.data = data
    self.expiresAt = expiresAt
  }
}
public protocol MediaByteCaching: Sendable {
  func load(_ key: MediaByteKey, owner: AccountRef?) async throws -> MediaCachedBytes?
  func store(_ data: Data, for key: MediaByteKey, owner: AccountRef?, maxAge: TimeInterval?)
    async throws -> MediaCachedBytes
  func remove(_ key: MediaByteKey, owner: AccountRef?) async throws
}
extension ImageAccess {
  var owner: AccountRef? { if case .account(let owner) = self { owner } else { nil } }
}
public enum ImageCachePolicy: Sendable, Hashable { case useCache, reload, cacheOnly }
public struct ImageRequest: Sendable, Hashable {
  public struct Identity: Sendable, Hashable {
    public let resource: ImageResource
    public let access: ImageAccess
    public let quality: ImageQuality
    public let maximumDimension: Int
    public let priority: NetworkPriority
    public let cachePolicy: ImageCachePolicy
  }
  public var identity: Identity {
    Identity(
      resource: resource, access: access, quality: quality,
      maximumDimension: maximumDimension, priority: priority, cachePolicy: cachePolicy)
  }
  /// What to ask the server for. Automatic quality never reads more pixels than the picture is
  /// decoded to: X's medium copy is 1,200 pixels on its longer side, so a timeline picture that
  /// is drawn no larger takes it, and the full-screen viewer still takes the large one.
  public var quality: ImageQuality {
    let resolved = preference.resolved(environment: environment)
    guard preference == .auto, resolved > .medium, maximumDimension <= Self.mediumDimension
    else { return resolved }
    switch resource.family {
    case .pbsParameters, .pbsSuffix, .directMessage: return .medium
    case .profileBanner, .opaque: return resolved
    }
  }
  private static let mediumDimension = 1_200
  public let resource: ImageResource
  public let access: ImageAccess
  public let preference: ImageQualityPreference
  public let environment: MediaEnvironment
  public let maximumDimension: Int
  public let priority: NetworkPriority
  public let cachePolicy: ImageCachePolicy
  public static let backgroundPriority: NetworkPriority = .background
  public static let normalPriority: NetworkPriority = .normal
  public static let interactivePriority: NetworkPriority = .interactive
  public init(
    resource: ImageResource, access: ImageAccess = .publicResource,
    preference: ImageQualityPreference = .auto, environment: MediaEnvironment,
    maximumDimension: Int, priority: NetworkPriority = .interactive,
    cachePolicy: ImageCachePolicy = .useCache
  ) {
    self.resource = resource
    self.access = access
    self.preference = preference
    self.environment = environment
    self.maximumDimension = maximumDimension
    self.priority = priority
    self.cachePolicy = cachePolicy
  }
  /// A measured size rounded up to 128-pixel steps. Resizing a window keeps one request, and
  /// its decoded image, until the size crosses a step instead of decoding again every frame.
  public static func displayDimension(_ pixels: CGFloat, limit: Int = 4_096) -> Int {
    guard pixels.isFinite, pixels > 0 else { return 1 }
    return min(limit, Int((min(pixels, CGFloat(limit)) / 128).rounded(.up)) * 128)
  }
}
public struct AuthorizedImageRequest: Sendable {
  public let request: URLRequest
  public let credential: CredentialRef?
  public init(request: URLRequest, credential: CredentialRef?) {
    self.request = request
    self.credential = credential
  }
}
public protocol ImageAuthorizing: Sendable {
  func validate(_ access: ImageAccess, credential: CredentialRef?) async throws
  func request(url: URL, access: ImageAccess) async throws -> AuthorizedImageRequest
  func allowsRedirect(from: URL, to: URL, access: ImageAccess) async throws -> Bool
  /// The lowercased header names every authorized request for `access` carries, when they never
  /// change. Vary reuse then needs no new authorized request; nil means one is built each time.
  func staticRequestHeaderNames(_ access: ImageAccess) -> Set<String>?
}
extension ImageAuthorizing {
  public func staticRequestHeaderNames(_ access: ImageAccess) -> Set<String>? { nil }
  public func allowsRedirect(from: URL, to: URL, access: ImageAccess) async throws -> Bool {
    if access == .publicResource { return true }
    return from.scheme?.lowercased() == to.scheme?.lowercased()
      && from.host?.lowercased() == to.host?.lowercased() && (from.port ?? 443) == (to.port ?? 443)
  }
}
public struct PublicImageAuthorization: ImageAuthorizing {
  public init() {}
  public func staticRequestHeaderNames(_ access: ImageAccess) -> Set<String>? { [] }
  public func validate(_ access: ImageAccess, credential: CredentialRef?) async throws {
    try Task.checkCancellation()
    guard access == .publicResource, credential == nil else {
      throw ImageLoadError.authenticationRequired
    }
  }
  public func request(url: URL, access: ImageAccess) async throws -> AuthorizedImageRequest {
    try await validate(access, credential: nil)
    try MediaURL.validate(url)
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    return AuthorizedImageRequest(request: request, credential: nil)
  }
}
public enum ImageLoadSource: Sendable, Equatable { case memory, disk, network }
public struct LoadedImage: Sendable {
  public let decoded: DecodedImage
  public let candidate: ImageCandidate
  public let source: ImageLoadSource
  private let initialCacheWriteFailed: Bool
  public let cacheWrite: ImageCacheWrite?
  public var cacheWriteFailed: Bool { initialCacheWriteFailed || cacheWrite?.state == .failed }
  public var cacheWritePending: Bool { cacheWrite?.state == .pending }
  public let isStale: Bool
  public init(
    decoded: DecodedImage, candidate: ImageCandidate, source: ImageLoadSource,
    cacheWriteFailed: Bool = false, isStale: Bool = false, cacheWrite: ImageCacheWrite? = nil
  ) {
    self.decoded = decoded
    self.candidate = candidate
    self.source = source
    initialCacheWriteFailed = cacheWriteFailed
    self.cacheWrite = cacheWrite
    self.isStale = isStale
  }
}

public protocol ImageLoading: AnyObject, Sendable {
  func validateAccess(_ access: ImageAccess) async throws
  func load(_ request: ImageRequest) async throws -> LoadedImage
  /// Called after `preview` returned nil for the same request: the loader may skip the cache
  /// lookups that preview already made.
  func load(_ request: ImageRequest, afterPreviewMiss: Bool) async throws -> LoadedImage
  func preview(_ request: ImageRequest) async throws -> LoadedImage?
}

extension ImageLoading {
  public func load(_ request: ImageRequest, afterPreviewMiss: Bool) async throws -> LoadedImage {
    try await load(request)
  }

  public func validateAccess(_ access: ImageAccess) async throws {
    try await PublicImageAuthorization().validate(access, credential: nil)
  }
}
