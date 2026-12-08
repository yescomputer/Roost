public import CoreGraphics
public import Foundation
public import Observation
import RoostApplication
public import RoostIdentity
public import RoostMedia
import RoostPlatform

#if canImport(UIKit)
  public import UIKit
#endif

/// The signed-in account's own profile picture, cut to a circle for the Me tab. A picture
/// belongs to one account session: another account never shows it, not even while its own
/// loads, and a load that finishes after the account or address changed is dropped.
@MainActor @Observable
public final class AccountAvatarModel {
  /// The picture's width and height in points, about the size of the other tabs' symbols.
  public static let diameter: CGFloat = 26
  /// Nil until this account's picture has loaded; the tab shows a person symbol meanwhile.
  public private(set) var picture: CGImage?
  #if canImport(UIKit)
    /// The picture as the tab bar draws it: in its own colours, never tinted like a symbol.
    public private(set) var icon: UIImage?
  #endif
  private struct Source: Equatable {
    let owner: AccountRef
    let url: URL?
    let scale: CGFloat
    let environment: MediaEnvironment
    let loader: ObjectIdentifier
  }
  @ObservationIgnored private var source: Source?
  @ObservationIgnored private var loader: (any ImageLoading)?
  @ObservationIgnored private var work: Task<Void, Never>?
  @ObservationIgnored private var waitingForPath = false
  public init() {}
  deinit { work?.cancel() }

  /// Shows the picture at `url` for `owner`, or none without an address. A new address for the
  /// same account keeps the picture shown until the new one has loaded.
  public func show(
    _ url: URL?, owner: AccountRef, loader: any ImageLoading, environment: MediaEnvironment,
    scale: CGFloat
  ) {
    let next = Source(
      owner: owner, url: url, scale: max(1, scale), environment: environment,
      loader: ObjectIdentifier(loader))
    guard next != source else { return }
    if source?.owner != owner { setPicture(nil, scale: next.scale) }
    source = next
    self.loader = loader
    load()
  }
  /// A picture that failed for want of a network path loads again once a usable path returns.
  public func networkPath(_ path: NetworkPathState) {
    guard waitingForPath, path.isSatisfied else { return }
    load()
  }
  /// A foreground return or a fresh profile read is a new opportunity after a transient
  /// failure. The same URL must not strand the tab icon for the rest of this session.
  public func retryIfMissing() {
    guard picture == nil, work == nil, source?.url != nil else { return }
    load()
  }
  public func clear() {
    work?.cancel()
    work = nil
    source = nil
    loader = nil
    waitingForPath = false
    setPicture(nil, scale: 1)
  }
  private func load() {
    work?.cancel()
    work = nil
    waitingForPath = false
    guard let source, let loader else { return }
    guard let url = source.url, let resource = try? ImageVariantResolver.resolve(url) else {
      setPicture(nil, scale: source.scale)
      return
    }
    let pixels = max(1, Int((Self.diameter * source.scale).rounded(.up)))
    let request = ImageRequest(
      resource: resource, access: .account(source.owner), environment: source.environment,
      maximumDimension: pixels)
    work = Task { @MainActor [weak self, loader] in
      for attempt in 0...1 {
        do {
          // A saved copy shows at once; the account's session may still be opening.
          if let preview = try await loader.preview(request) {
            try Task.checkCancellation()
            self?.accept(
              Self.circle(preview.decoded.image, pixels: pixels), for: source, final: false)
          }
          let image = try await loader.load(request)
          try Task.checkCancellation()
          self?.accept(Self.circle(image.decoded.image, pixels: pixels), for: source, final: true)
          return
        } catch {
          guard !Task.isCancelled else { return }
          if ImagePresentation.isLoadCancellation(error), attempt == 0 { continue }
          self?.failed(for: source, withoutPath: Self.withoutPath(error))
          return
        }
      }
    }
  }
  private func accept(_ picture: CGImage?, for source: Source, final: Bool) {
    guard source == self.source else { return }
    if final { work = nil }
    // A picture that cannot be drawn leaves the one shown, if any.
    if let picture { setPicture(picture, scale: source.scale) }
  }
  private func failed(for source: Source, withoutPath: Bool) {
    guard source == self.source else { return }
    work = nil
    waitingForPath = withoutPath
  }
  private func setPicture(_ picture: CGImage?, scale: CGFloat) {
    self.picture = picture
    #if canImport(UIKit)
      icon = picture.map {
        UIImage(cgImage: $0, scale: scale, orientation: .up).withRenderingMode(.alwaysOriginal)
      }
    #endif
  }
  private nonisolated static func withoutPath(_ error: any Error) -> Bool {
    ApplicationErrors.awaitsNetworkPath(error)
  }
  /// The image filling a circle `pixels` across, its longer side cropped evenly; transparent
  /// outside the circle.
  nonisolated static func circle(_ image: CGImage, pixels: Int) -> CGImage? {
    guard image.width > 0, image.height > 0, pixels > 0,
      let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = unsafe CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    let side = CGFloat(pixels)
    let fill = max(side / CGFloat(image.width), side / CGFloat(image.height))
    let width = CGFloat(image.width) * fill
    let height = CGFloat(image.height) * fill
    context.interpolationQuality = .high
    context.addEllipse(in: CGRect(x: 0, y: 0, width: side, height: side))
    context.clip()
    context.draw(
      image, in: CGRect(x: (side - width) / 2, y: (side - height) / 2, width: width, height: height)
    )
    return context.makeImage()
  }
}
