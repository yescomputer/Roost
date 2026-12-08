import Foundation
import Observation
import RoostAppleBridges
import RoostDomain
import RoostMedia
import RoostPlatform
import SwiftUI

/// Renders a static shareable post image strictly from the current timeline snapshot and
/// ownership-validated decoded media. Preserves sensitive-media warning masks as placeholders,
/// generates QR codes offline without network calls, validates character/dimension/pixel budgets
/// before bitmap allocation, and aborts if account ownership or post visibility changes mid-flight.
@MainActor @Observable final class PostImageExportModel {
  #if DEBUG
    @ObservationIgnored var debugProbeSink = DebugProbeSink()

    private func recordExportEvent(
      _ snapshot: PostImageSnapshot, event: String, artifact: PostImageArtifact? = nil
    ) {
      debugProbeSink.recordPostImage(snapshot, event: event, artifact: artifact)
    }
  #else
    private func recordExportEvent(
      _ snapshot: PostImageSnapshot, event: String, artifact: PostImageArtifact? = nil
    ) {}
  #endif
  private(set) var artifact: PostImageArtifact?
  private(set) var preparing = false
  private(set) var saving = false
  private(set) var sharing = false
  private(set) var saved = false
  private(set) var failure: PostImageExportFailure?
  private(set) var saveFailure: MediaSaveFailure?
  private(set) var file: PreparedMediaFile?
  private(set) var assetsNeedReload = false
  var canRegenerate: Bool {
    (failure != nil || assetsNeedReload) && !preparing && !saving && !sharing && file == nil
  }
  /// Prepared bitmaps depend only on the snapshot, media environment and limits, so a theme,
  /// QR or translation toggle renders again without fetching or decoding them again.
  private struct AssetsKey: Equatable, Sendable {
    let snapshot: PostImageSnapshot
    let environment: MediaEnvironment
    let limits: PostImageExportLimits
  }
  @ObservationIgnored private var preparedAssets: (key: AssetsKey, assets: PostImageAssets)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var work: Task<Void, Never>?
  @ObservationIgnored private var operation: Task<Void, Never>?
  @ObservationIgnored private var operationID = UUID()
  deinit {
    work?.cancel()
    operation?.cancel()
  }

  func generate(
    _ snapshot: PostImageSnapshot, images: any ImageLoading, environment: MediaEnvironment,
    limits: PostImageExportLimits = PostImageExportLimits(), colorScheme: ColorScheme,
    dynamicType: DynamicTypeSize, locale: Locale, layoutDirection: LayoutDirection,
    options: PostImageRenderOptions = .init(),
    validateSources: (@Sendable () async throws -> Void)? = nil
  ) {
    guard !saving, !sharing, file == nil else { return }
    let reusable = preparedAssets
    cancel()
    preparedAssets = reusable
    let token = UUID()
    generation = token
    preparing = true
    work = Task { [weak self] in
      defer {
        if let self, self.generation == token {
          self.preparing = false
          self.work = nil
        }
      }
      do {
        let key = AssetsKey(snapshot: snapshot, environment: environment, limits: limits)
        let assets: PostImageAssets
        if let reusable, reusable.key == key {
          try await validateSources?()
          try PostImageAssetPreparer.checkContent(
            snapshot, limits: limits, includesTranslation: options.includesTranslation)
          try await images.validateAccess(.account(snapshot.owner))
          assets = reusable.assets
        } else {
          assets = try await PostImageAssetPreparer.prepare(
            snapshot, loader: images, environment: environment, limits: limits,
            includesTranslation: options.includesTranslation, validateSources: validateSources)
          // Incomplete or stale assets are fetched again on the next generation.
          if !assets.needsReload, self?.generation == token {
            self?.preparedAssets = (key, assets)
          }
        }
        guard self?.generation == token, !Task.isCancelled else { return }
        let image = try PostImageRenderer.render(
          snapshot, assets: assets, limits: limits, colorScheme: colorScheme,
          dynamicType: dynamicType, locale: locale, layoutDirection: layoutDirection,
          options: options)
        let bytes = try await PostImageRenderer.encode(image, maximumBytes: limits.maximumPNGBytes)
        // Visibility is checked again when the image is saved or shared.
        try await images.validateAccess(.account(snapshot.owner))
        guard let self, self.generation == token, !Task.isCancelled else { return }
        self.artifact = PostImageArtifact(image: image, png: bytes)
        self.assetsNeedReload = assets.needsReload
        self.recordExportEvent(snapshot, event: "generated", artifact: self.artifact)
        self.preparing = false
        self.work = nil
      } catch {
        guard let self, self.generation == token else { return }
        self.preparing = false
        self.work = nil
        if !(error is CancellationError) {
          self.failure =
            (error as? PostVisibilityReadError).map { PostImageExportFailure(visibility: $0) }
            ?? (error as? PostImageExportFailure) ?? .renderingFailed
        }
      }
    }
  }
  func save(
    _ snapshot: PostImageSnapshot, saver: MediaSaver,
    validateSources: (@Sendable () async throws -> Void)? = nil
  ) {
    guard let artifact, !preparing, !saving, !sharing, file == nil, !saved else { return }
    let token = UUID()
    operationID = token
    saving = true
    saveFailure = nil
    operation = Task { [weak self] in
      do {
        _ = try await saver.savePNG(
          artifact.png, owner: snapshot.owner, validateSources: validateSources)
        // A submitted Photos transaction can finish after cancellation or account switching.
        // Its result is not attached to a later generation or offered as a failed retry.
        guard let self, self.operationID == token else { return }
        self.saving = false
        self.saved = true
        self.recordExportEvent(snapshot, event: "photos-saved")
        self.operation = nil
      } catch {
        guard let self, self.operationID == token else { return }
        self.saving = false
        self.operation = nil
        if !(error is CancellationError) {
          self.saveFailure =
            (error as? PostVisibilityReadError).map { MediaSaveFailure(visibility: $0) }
            ?? (error as? MediaSaveFailure) ?? .saveFailed
        }
      }
    }
  }
  func share(
    _ snapshot: PostImageSnapshot, saver: MediaSaver,
    validateSources: (@Sendable () async throws -> Void)? = nil
  ) {
    guard let artifact, !preparing, !saving, !sharing, file == nil else { return }
    let token = UUID()
    operationID = token
    sharing = true
    saveFailure = nil
    operation = Task { [weak self] in
      do {
        let file = try await saver.preparePNG(
          artifact.png, owner: snapshot.owner, validateSources: validateSources)
        guard let self, self.operationID == token, !Task.isCancelled else {
          file.close()
          return
        }
        self.file = file
        self.recordExportEvent(snapshot, event: "file-prepared")
        self.sharing = false
        self.operation = nil
      } catch {
        guard let self, self.operationID == token else { return }
        self.sharing = false
        self.operation = nil
        if !(error is CancellationError) {
          self.saveFailure =
            (error as? PostVisibilityReadError).map { MediaSaveFailure(visibility: $0) }
            ?? (error as? MediaSaveFailure) ?? .saveFailed
        }
      }
    }
  }
  func shareFinished(_ id: UUID) {
    guard file?.id == id else { return }
    file?.close()
    file = nil
  }
  func suspendPreparation() {
    generation = UUID()
    work?.cancel()
    work = nil
    preparing = false
    if sharing {
      operationID = UUID()
      operation?.cancel()
      operation = nil
      sharing = false
    }
  }
  func cancel() {
    preparedAssets = nil
    generation = UUID()
    operationID = UUID()
    work?.cancel()
    work = nil
    operation?.cancel()
    operation = nil
    preparing = false
    saving = false
    sharing = false
    artifact = nil
    assetsNeedReload = false
    failure = nil
    saveFailure = nil
    saved = false
    // A presented system activity retains its own file until completion/dismantle.
    file = nil
  }
}
