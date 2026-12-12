public import Foundation
import ImageIO
import Photos
public import RoostDomain
public import RoostIdentity
public import RoostMedia
public import RoostNetworking
import Synchronization

/// Add-only access to Photos. Roost never reads the library, so it never asks to.
public nonisolated enum PhotoSaveAuthorization: Sendable, Equatable {
  case notDetermined, denied, restricted, allowed
}

public nonisolated protocol PhotoLibrarySaving: Sendable {
  func authorization() async -> PhotoSaveAuthorization
  /// Shows the system prompt; only called while the status is not determined.
  func requestAuthorization() async -> PhotoSaveAuthorization
  func save(_ file: URL, as kind: MediaSaveKind) async throws
}

public nonisolated struct SystemPhotoLibrary: PhotoLibrarySaving {
  private let onSave: (@Sendable (String, MediaSaveKind) -> Void)?
  public init(onSave: (@Sendable (String, MediaSaveKind) -> Void)? = nil) {
    self.onSave = onSave
  }
  public func authorization() async -> PhotoSaveAuthorization {
    Self.map(PHPhotoLibrary.authorizationStatus(for: .addOnly))
  }
  public func requestAuthorization() async -> PhotoSaveAuthorization {
    Self.map(await PHPhotoLibrary.requestAuthorization(for: .addOnly))
  }
  public func save(_ file: URL, as kind: MediaSaveKind) async throws {
    let createdID = Mutex<String?>(nil)
    try await PHPhotoLibrary.shared().performChanges {
      let request = PHAssetCreationRequest.forAsset()
      request.addResource(
        with: kind == .photo ? .photo : .video, fileURL: file, options: nil)
      createdID.withLock { $0 = request.placeholderForCreatedAsset?.localIdentifier }
    }
    if let id = createdID.withLock({ $0 }) { onSave?(id, kind) }
  }
  private static func map(_ status: PHAuthorizationStatus) -> PhotoSaveAuthorization {
    switch status {
    case .notDetermined: .notDetermined
    case .restricted: .restricted
    case .denied: .denied
    // Limited access concerns reading; adding is allowed either way.
    case .authorized, .limited: .allowed
    @unknown default: .denied
    }
  }
}

public nonisolated enum MediaSaveFailure: Error, Sendable, Equatable {
  /// No supported media download source exists.
  case noDirectFile
  case unsupported
  /// Photos access was declined; only Settings can change that now.
  case notAllowed
  /// Photos access is blocked by a restriction the person cannot lift here.
  case restricted
  /// The download found no network path.
  case offline
  case tooLarge
  case downloadFailed
  /// The file was not the photo or video it claimed to be.
  case invalidFile
  case saveFailed
  case hlsLiveStream, hlsEncrypted, hlsUnsupported, hlsExportFailed
  case contentRestricted
  case downloadNotAllowed, downloadPermissionMissing, downloadPermissionReadFailed
  case visibilityUnknown, visibilityReadFailed
  public init(visibility: PostVisibilityReadError) {
    switch visibility {
    case .restricted: self = .contentRestricted
    case .unknown: self = .visibilityUnknown
    case .readFailed: self = .visibilityReadFailed
    }
  }
}

public nonisolated struct MediaSaveResult: Sendable, Equatable {
  public let kind: MediaSaveKind
  public let semanticKind: MediaKind
  public init(kind: MediaSaveKind, semanticKind: MediaKind) {
    self.kind = kind
    self.semanticKind = semanticKind
  }
}

/// A checked file stays alive through its Photos transaction or system share activity.
public nonisolated final class PreparedMediaFile: Sendable, Identifiable {
  public let id = UUID()
  public let url: URL
  public let result: MediaSaveResult
  private let directory: URL
  private let closed = Mutex(false)
  init(url: URL, result: MediaSaveResult, directory: URL) {
    self.url = url
    self.result = result
    self.directory = directory
  }
  public func close() {
    let remove = closed.withLock { value in
      guard !value else { return false }
      value = true
      return true
    }
    if remove { try? FileManager.default.removeItem(at: directory) }
  }
  deinit { close() }
}

public nonisolated enum MediaSaveStage: Sendable, Equatable { case preparing, submitting }

/// Downloads have no credentials; every account-bound phase validates its captured owner.
public nonisolated struct MediaSaver: Sendable {
  private let downloader: any FileDownloading
  private let hls: any HLSFilePreparing
  private let library: any PhotoLibrarySaving
  private let directory: URL
  private let startupCleanup: Task<Void, Never>?
  private let validateOwner: (@Sendable (AccountRef) async throws -> Void)?
  private let validateMedia: (@Sendable (Media, PostAppearance?, AccountRef) async throws -> Void)?
  private let checkDownloadPermission:
    (@Sendable (Media, PostAppearance?, AccountRef) async throws -> Void)?
  public init(
    downloader: any FileDownloading, library: any PhotoLibrarySaving, directory: URL,
    validateMedia: @escaping @Sendable (Media, PostIdentity?, AccountRef) async throws -> Void,
    validateOwner: (@Sendable (AccountRef) async throws -> Void)? = nil,
    checkDownloadPermission: (@Sendable (Media, PostIdentity?, AccountRef) async throws -> Void)? =
      nil,
    hls: any HLSFilePreparing = HLSFilePreparer(),
    startupCleanup: Task<Void, Never>? = nil
  ) {
    self.downloader = downloader
    self.hls = hls
    self.library = library
    self.directory = directory
    self.startupCleanup = startupCleanup
    self.validateOwner = validateOwner
    self.validateMedia = { media, appearance, owner in
      try await validateMedia(media, appearance?.original ?? appearance?.post, owner)
    }
    if let check = checkDownloadPermission {
      self.checkDownloadPermission = { media, appearance, owner in
        try await check(media, appearance?.original ?? appearance?.post, owner)
      }
    } else {
      self.checkDownloadPermission = nil
    }
  }
  public init(
    downloader: any FileDownloading, library: any PhotoLibrarySaving, directory: URL,
    validateAppearance:
      @escaping @Sendable (Media, PostAppearance?, AccountRef) async throws -> Void,
    validateOwner: (@Sendable (AccountRef) async throws -> Void)? = nil,
    checkAppearancePermission: (
      @Sendable (Media, PostAppearance?, AccountRef) async throws -> Void
    )? = nil,
    hls: any HLSFilePreparing = HLSFilePreparer(),
    startupCleanup: Task<Void, Never>? = nil
  ) {
    self.downloader = downloader
    self.hls = hls
    self.library = library
    self.directory = directory
    self.startupCleanup = startupCleanup
    self.validateOwner = validateOwner
    self.validateMedia = validateAppearance
    self.checkDownloadPermission = checkAppearancePermission
  }
  public init(
    downloader: any FileDownloading, library: any PhotoLibrarySaving, directory: URL,
    validateOwner: (@Sendable (AccountRef) async throws -> Void)? = nil,
    hls: any HLSFilePreparing = HLSFilePreparer(),
    startupCleanup: Task<Void, Never>? = nil
  ) {
    self.downloader = downloader
    self.hls = hls
    self.library = library
    self.directory = directory
    self.startupCleanup = startupCleanup
    self.validateOwner = validateOwner
    validateMedia = nil
    checkDownloadPermission = nil
  }
  private func validate(_ owner: AccountRef?) async throws {
    try Task.checkCancellation()
    if let owner { try await validateOwner?(owner) }
    try Task.checkCancellation()
  }
  private func validate(
    _ media: Media, owner: AccountRef?, post: PostIdentity?, appearance: PostAppearance?
  ) async throws {
    try await validate(owner)
    if let owner, let validateMedia {
      do {
        try await validateMedia(media, appearance ?? post.map { PostAppearance(post: $0) }, owner)
      } catch is OwnershipError {
        throw OwnershipError.superseded
      } catch is CancellationError {
        throw CancellationError()
      } catch let error as MediaDownloadPermissionError {
        throw Self.permissionFailure(error)
      } catch let error as PostVisibilityReadError {
        throw MediaSaveFailure(visibility: error)
      } catch {
        throw MediaSaveFailure.contentRestricted
      }
    } else if !MediaAccess(warning: nil, isRevealed: false).canDownload(media) {
      throw MediaSaveFailure.contentRestricted
    }
    try Task.checkCancellation()
  }
  private func checkPermission(
    _ media: Media, owner: AccountRef?, post: PostIdentity?, appearance: PostAppearance?
  ) async throws {
    try await validate(owner)
    if let owner, let checkDownloadPermission {
      do {
        try await checkDownloadPermission(
          media, appearance ?? post.map { PostAppearance(post: $0) }, owner)
      } catch let error as MediaDownloadPermissionError {
        throw Self.permissionFailure(error)
      } catch let error as PostVisibilityReadError {
        throw MediaSaveFailure(visibility: error)
      }
    }
  }
  /// Access and visibility are checked before the download and once more before the file is
  /// handed out, not around each downloaded piece.
  @concurrent public func prepare(
    _ media: Media, owner: AccountRef? = nil, post: PostIdentity? = nil,
    appearance: PostAppearance? = nil, selection: MediaDownloadSelection = .best
  ) async throws -> PreparedMediaFile {
    try await checkPermission(media, owner: owner, post: post, appearance: appearance)
    try await validate(media, owner: owner, post: post, appearance: appearance)
    return try await download(
      media, owner: owner, post: post, appearance: appearance, selection: selection,
      validatesResult: true)
  }
  @concurrent private func download(
    _ media: Media, owner: AccountRef?, post: PostIdentity?, appearance: PostAppearance?,
    selection: MediaDownloadSelection, validatesResult: Bool
  ) async throws -> PreparedMediaFile {
    let plan: MediaSavePlan
    switch MediaSavePlanner.plan(media, selection: selection) {
    case .success(let value): plan = value
    case .failure(.noDirectFile): throw MediaSaveFailure.noDirectFile
    case .failure(.unsupportedMedia): throw MediaSaveFailure.unsupported
    }
    try Task.checkCancellation()
    await startupCleanup?.value
    try Task.checkCancellation()
    let work = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    } catch { throw MediaSaveFailure.downloadFailed }
    do {
      let downloaded: URL
      do {
        if plan.container == .hls {
          downloaded = try await hls.prepare(plan.url, directory: work, downloader: downloader) {
            try await self.validate(media, owner: owner, post: post, appearance: appearance)
          }
        } else {
          downloaded = try await downloader.download(
            plan.url, to: work.appendingPathComponent("download"), maximumBytes: plan.maximumBytes
          ).url
        }
      } catch {
        if Task.isCancelled || error is CancellationError { throw CancellationError() }
        if let failure = error as? HLSFailure {
          throw switch failure {
          case .liveStream: MediaSaveFailure.hlsLiveStream
          case .encryptedStream: MediaSaveFailure.hlsEncrypted
          case .invalidPlaylist, .unsupportedLayout: MediaSaveFailure.hlsUnsupported
          case .exportFailed: MediaSaveFailure.hlsExportFailed
          }
        }
        if error is OwnershipError || error is MediaSaveFailure { throw error }
        if error is URLError, ResponseDecoder.transportFailure(error).awaitsNetworkPath {
          throw MediaSaveFailure.offline
        }
        if (error as? FileDownloadError) == .tooLarge { throw MediaSaveFailure.tooLarge }
        throw MediaSaveFailure.downloadFailed
      }
      try Task.checkCancellation()
      let checked: CheckedMediaFile
      do { checked = try MediaFileCheck.check(downloaded, as: plan.kind) } catch {
        throw MediaSaveFailure.invalidFile
      }
      if validatesResult {
        try await validate(media, owner: owner, post: post, appearance: appearance)
      }
      return PreparedMediaFile(
        url: checked.url, result: MediaSaveResult(kind: plan.kind, semanticKind: plan.semanticKind),
        directory: work)
    } catch {
      try? FileManager.default.removeItem(at: work)
      throw error
    }
  }
  private static func permissionFailure(_ error: MediaDownloadPermissionError) -> MediaSaveFailure {
    switch error {
    case .denied: .downloadNotAllowed
    case .missing: .downloadPermissionMissing
    case .readFailed: .downloadPermissionReadFailed
    }
  }
  @concurrent public func save(
    _ media: Media, owner: AccountRef? = nil, post: PostIdentity? = nil,
    appearance: PostAppearance? = nil, selection: MediaDownloadSelection = .best,
    stage: (@Sendable (MediaSaveStage) async -> Void)? = nil
  ) async throws -> MediaSaveResult {
    try await checkPermission(media, owner: owner, post: post, appearance: appearance)
    try await validate(media, owner: owner, post: post, appearance: appearance)
    switch MediaSavePlanner.plan(media, selection: selection) {
    case .success: break
    case .failure(.noDirectFile): throw MediaSaveFailure.noDirectFile
    case .failure(.unsupportedMedia): throw MediaSaveFailure.unsupported
    }
    var authorization = await library.authorization()
    if authorization == .notDetermined {
      try await validate(media, owner: owner, post: post, appearance: appearance)
      authorization = await library.requestAuthorization()
    }
    switch authorization {
    case .allowed: break
    case .restricted: throw MediaSaveFailure.restricted
    case .denied, .notDetermined: throw MediaSaveFailure.notAllowed
    }
    await stage?(.preparing)
    let file = try await download(
      media, owner: owner, post: post, appearance: appearance, selection: selection,
      validatesResult: false)
    defer { file.close() }
    await stage?(.submitting)
    try await validate(media, owner: owner, post: post, appearance: appearance)
    // Cancellation after submission cannot undo Photos. Await the independent transaction
    // and retain its explicit result before releasing the file or starting another item.
    let transaction = Task { try await library.save(file.url, as: file.result.kind) }
    do { try await transaction.value } catch { throw MediaSaveFailure.saveFailed }
    return file.result
  }

  /// A generated PNG has its own lease for each activity. Saving and sharing never delete
  /// one another's file, and preparing a share does not request Photos authorization.
  @concurrent public func preparePNG(
    _ bytes: Data, owner: AccountRef? = nil,
    validateSources: (@Sendable () async throws -> Void)? = nil
  ) async throws
    -> PreparedMediaFile
  {
    try await preparePNG(bytes, owner: owner, validateSources: validateSources, beforeUse: true)
  }
  /// Checks access before writing and, unless the caller checks right before using the file,
  /// once more before handing it out. The header is inspected without decoding the bitmap.
  @concurrent private func preparePNG(
    _ bytes: Data, owner: AccountRef?, validateSources: (@Sendable () async throws -> Void)?,
    beforeUse: Bool
  ) async throws -> PreparedMediaFile {
    try await validate(owner)
    try await validateSources?()
    guard !bytes.isEmpty, bytes.count <= 32 * 1_024 * 1_024 else {
      throw MediaSaveFailure.tooLarge
    }
    guard
      let source = CGImageSourceCreateWithData(
        bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetType(source) as String? == "public.png",
      CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) == 1,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
      let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
      width > 0, height > 0, width <= 16_384, height <= 16_384,
      width <= 12_000_000 / height
    else { throw MediaSaveFailure.invalidFile }
    try Task.checkCancellation()
    await startupCleanup?.value
    try Task.checkCancellation()
    let work = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      var protected = work
      try protected.setResourceValues(values)
      #if os(iOS)
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.complete], ofItemAtPath: work.path)
      #endif
      let url = work.appendingPathComponent("Roost.png")
      try bytes.write(to: url, options: .atomic)
      if beforeUse {
        try await validate(owner)
        try await validateSources?()
      }
      return PreparedMediaFile(
        url: url, result: MediaSaveResult(kind: .photo, semanticKind: .image), directory: work)
    } catch {
      try? FileManager.default.removeItem(at: work)
      if error is CancellationError || error is OwnershipError { throw error }
      if let error = error as? PostVisibilityReadError { throw MediaSaveFailure(visibility: error) }
      throw MediaSaveFailure.saveFailed
    }
  }
  @concurrent public func savePNG(
    _ bytes: Data, owner: AccountRef? = nil,
    validateSources: (@Sendable () async throws -> Void)? = nil
  ) async throws -> MediaSaveResult {
    let file = try await preparePNG(
      bytes, owner: owner, validateSources: validateSources, beforeUse: false)
    defer { file.close() }
    var authorization = await library.authorization()
    if authorization == .notDetermined {
      try await validate(owner)
      try await validateSources?()
      authorization = await library.requestAuthorization()
    }
    switch authorization {
    case .allowed: break
    case .restricted: throw MediaSaveFailure.restricted
    case .denied, .notDetermined: throw MediaSaveFailure.notAllowed
    }
    try await validate(owner)
    try await validateSources?()
    let transaction = Task { try await library.save(file.url, as: .photo) }
    do { try await transaction.value } catch { throw MediaSaveFailure.saveFailed }
    return file.result
  }
}
