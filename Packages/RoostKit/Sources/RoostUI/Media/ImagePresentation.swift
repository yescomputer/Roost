import Foundation
public import Observation
import RoostApplication
public import RoostMedia
import RoostPlatform

public enum ImagePresentationPhase: Sendable, Equatable { case idle, loading, loaded, failed }

@MainActor @Observable
public final class ImagePresentation: LazyStateInitializable {
  public private(set) var image: LoadedImage?
  public private(set) var phase: ImagePresentationPhase = .idle
  /// The last load failed because the device had no usable network path; a newer path can
  /// retry it, while other failures wait for the person.
  public private(set) var failedWithoutPath = false
  private var input: ImageRequest.Identity?
  private var source: ObjectIdentifier?
  /// The image shown belongs to this picture whatever quality, size or priority was asked.
  private struct Display: Equatable {
    let resource: ImageResource
    let access: ImageAccess
    let loader: ObjectIdentifier
  }
  private var display: Display?
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private var work: Task<Void, Never>?
  public init() {}
  deinit { work?.cancel() }

  public func start(_ request: ImageRequest, using loader: any ImageLoading) {
    let next = Display(
      resource: request.resource, access: request.access, loader: ObjectIdentifier(loader))
    if image != nil, display == next {
      // The same picture at another quality or size: the shown pixels stay until the new
      // ones arrive, so an upgrade never flashes the placeholder or resets a zoom.
      generation &+= 1
      work?.cancel()
      work = nil
      failedWithoutPath = false
    } else {
      cancel()
    }
    let token = generation
    input = request.identity
    source = ObjectIdentifier(loader)
    display = next
    phase = .loading
    work = Task { @MainActor [weak self, loader] in
      // Cache invalidation can cancel shared work without cancelling this visible consumer.
      // Retry that cancellation once; disappearance and ownership failures never retry.
      for attempt in 0...1 {
        do {
          let preview = try await loader.preview(request)
          if let preview {
            try Task.checkCancellation()
            let final = Self.satisfies(preview, request)
            self?.accept(preview, token: token, final: final)
            if final { return }
          }
          try Task.checkCancellation()
          let image = try await loader.load(request, afterPreviewMiss: preview == nil)
          try Task.checkCancellation()
          self?.accept(image, token: token, final: true)
          return
        } catch {
          if !Task.isCancelled, Self.isLoadCancellation(error), attempt == 0 { continue }
          if Task.isCancelled {
            self?.finishCancellation(token)
          } else {
            self?.fail(token, withoutPath: Self.withoutPath(error))
          }
          return
        }
      }
    }
  }
  /// A preview is the final image when `load` would return the same cached answer: fresh, not a
  /// forced reload, and at least the quality that load accepts from the cache.
  nonisolated static func satisfies(_ preview: LoadedImage, _ request: ImageRequest) -> Bool {
    switch request.cachePolicy {
    case .reload: return false
    case .cacheOnly: return true
    case .useCache: break
    }
    guard !preview.isStale, request.resource.candidates.contains(preview.candidate) else {
      return false
    }

    let desired = request.preference.resolved(environment: request.environment)
    guard let minimum = request.resource.candidate(for: desired)?.quality,
      let quality = preview.candidate.quality
    else { return true }
    return quality >= minimum
  }
  nonisolated static func isLoadCancellation(_ error: any Error) -> Bool {
    error is CancellationError || (error as? URLError)?.code == .cancelled
  }
  public func owns(_ request: ImageRequest, loader: any ImageLoading) -> Bool {
    input == request.identity && source == ObjectIdentifier(loader)
  }
  /// The shown image is this request's picture, possibly at another quality or size.
  public func displays(_ request: ImageRequest, loader: any ImageLoading) -> Bool {
    image != nil
      && display
        == Display(
          resource: request.resource, access: request.access, loader: ObjectIdentifier(loader))
  }
  /// Stops the request under way and keeps any image already shown.
  public func suspend() {
    guard work != nil else { return }
    generation &+= 1
    work?.cancel()
    work = nil
    if image == nil { phase = .idle }
  }
  public func cancel() {
    generation &+= 1
    work?.cancel()
    work = nil
    image = nil
    input = nil
    source = nil
    display = nil
    phase = .idle
    failedWithoutPath = false
  }
  private func accept(_ image: LoadedImage, token: UInt64, final: Bool) {
    guard token == generation else { return }
    self.image = image
    if final {
      phase = .loaded
      work = nil
    }
  }
  private nonisolated static func withoutPath(_ error: any Error) -> Bool {
    ApplicationErrors.awaitsNetworkPath(error)
  }
  private func fail(_ token: UInt64, withoutPath: Bool) {
    guard token == generation else { return }
    phase = .failed
    failedWithoutPath = withoutPath
    work = nil
    // A cached preview remains useful when the final network image failed.
  }
  private func finishCancellation(_ token: UInt64) {
    guard token == generation else { return }
    image = nil
    phase = .idle
    work = nil
  }
}
