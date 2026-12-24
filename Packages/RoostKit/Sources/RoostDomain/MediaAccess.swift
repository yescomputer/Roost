public nonisolated enum MediaDownloadPermissionError: Error, Sendable, Equatable {
  case denied, missing, readFailed
}

public nonisolated enum PostVisibilityReadError: Error, Sendable, Equatable {
  case restricted, unknown, readFailed
}

/// Every surface and export uses this same decision. A local reveal grants viewing only.
public nonisolated struct MediaAccess: Sendable, Equatable {
  public enum DownloadPermission: Sendable, Equatable { case allowed, denied, unknown }
  public let warning: PostMediaWarning?
  public let isRevealed: Bool
  public let available: Bool
  public let downloads: [MediaIdentity: DownloadPermission]
  public let requiresMembership: Bool
  public init(
    warning: PostMediaWarning?, isRevealed: Bool, available: Bool = true,
    possiblySensitive: Bool? = nil, settings: SensitiveMediaSettings? = nil,
    downloads: [MediaIdentity: DownloadPermission] = [:], requiresMembership: Bool = false
  ) {
    // This device's choice shows media under either mark (a warning or the post's flag) unless X
    // refuses it for the account. Without that choice X's setting decides: it does not override
    // a warning, and its eligibility and categories must be known; unknown always warns.
    let shown = settings?.showsOnDevice == true && settings?.isRefusedByX == false
    let allow =
      settings?.displaySensitiveMedia == true && settings?.canAllow == true
      && settings?.adult != nil && settings?.other != nil && settings?.violent != nil
      && settings?.adult != .hide && settings?.other != .hide && settings?.violent != .hide
    self.warning =
      shown
      ? nil
      : warning
        ?? (possiblySensitive == true && !allow ? PostMediaWarning(title: nil, text: nil) : nil)
    self.isRevealed = isRevealed
    self.available = available
    self.downloads = downloads
    self.requiresMembership = requiresMembership
  }
  public var isAllowed: Bool { available && (warning == nil || isRevealed) }
  public var isMasked: Bool { available && warning != nil && !isRevealed }
  public var canExport: Bool { available && warning == nil }
  /// Returns a viewing-only revealed copy; `canExport` and `canDownload` remain gated on `warning == nil`.
  public func revealedForViewing() -> MediaAccess {
    MediaAccess(
      warning: warning, isRevealed: true, available: available, downloads: downloads,
      requiresMembership: requiresMembership)
  }
  public func canView(_ media: Media) -> Bool {
    isAllowed && (!requiresMembership || downloads[media.id] != nil)
  }
  public func canDownload(_ media: Media) -> Bool {
    canExport && canView(media)
  }
  public func downloadPermission(_ media: Media) -> DownloadPermission {
    if let permission = downloads[media.id] { return permission }
    switch media.allowDownload {
    case true?: return .allowed
    case false?: return .denied
    case nil: return .unknown
    }
  }
  /// The remote download flag is informational. Viewing, account ownership and content
  /// restrictions still apply to every file export.
  public func canRequestDownload(_ media: Media) -> Bool {
    canDownload(media)
  }
}
