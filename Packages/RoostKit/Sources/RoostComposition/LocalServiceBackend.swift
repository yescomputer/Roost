public import Foundation
import RoostAppleBridges
public import RoostApplication
public import RoostDomain
public import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPlatform

/// Offline/local-only backend: never prewarms web material and disables all live X endpoints.
@MainActor public struct LocalServiceBackend: ServiceBackend {
  public let mode: BackendMode = .local
  public let capabilities: ServiceCapabilities = .local
  public let prewarmsLiveSession: Bool = false

  public init() {}

  public func makeCoreAdapters(context: ServiceBackendContext) -> CoreBackendAdapters {
    CoreBackendAdapters()
  }

  public func makeTimelineAdapters(context: ServiceBackendContext) -> TimelineBackendAdapters {
    let source = LiveTimelineDataSource(
      context: context.requests,
      catalog: nil,
      customSources: context.customTimelineSources)
    let permissionSource = LiveTimelineDataSource(context: context.requests, catalog: nil)
    return TimelineBackendAdapters(source: source, permissionSource: permissionSource)
  }

  public func makeReadingAdapters(
    context: ServiceBackendContext, reader: TimelineReader
  ) -> ReadingBackendAdapters {
    ReadingBackendAdapters(
      snoozeTopics: LiveSnoozeTopicSource(context: context.plainRequests, catalog: nil),
      translator: LivePostTranslator(context: context.requests, catalog: nil),
      paths: SystemNetworkPaths(),
      imageTransport: DeferredHTTPTransport { try URLSessionTransport() })
  }

  public func makeActionAdapters(
    context: ServiceBackendContext, reader: TimelineReader
  ) -> ActionBackendAdapters {
    let requests = context.requests
    let managementVerifier = LiveThreadPostVerifier(
      context: requests, kind: "post-management-detail", scope: .page, sharing: true)
    return ActionBackendAdapters(
      following: LiveFollowing(context: requests, catalog: nil),
      mutations: LivePostMutations(context: requests, catalog: nil),
      pollVotes: LivePollVotes(context: context.pollRequests),
      deletionFactory: { LivePostPublisher(context: requests, catalog: nil) },
      managementVerifier: managementVerifier,
      userActions: LiveUserActions(context: requests, reader: reader))
  }

  public func makeCollectionAdapters(context: ServiceBackendContext) -> CollectionBackendAdapters {
    CollectionBackendAdapters()
  }

  public func makeSettingsAdapters(context: ServiceBackendContext) -> SettingsBackendAdapters {
    SettingsBackendAdapters(
      ruleListTransport: DeferredHTTPTransport { try URLSessionTransport() },
      updateChecker: GitHubReleaseChecker(
        transport: DeferredHTTPTransport { try URLSessionTransport() }))
  }

  public func makePublishingAdapters(
    context: ServiceBackendContext,
    quoteAddress: @escaping @Sendable (PostIdentity, AccountRef) async -> URL?
  ) -> PublishingBackendAdapters {
    let publisher = LivePostPublisher(
      context: context.requests, catalog: nil, quoteAddress: quoteAddress)
    return PublishingBackendAdapters(
      publishing: publisher,
      threadVerifier: LiveThreadPostVerifier(context: context.requests),
      uploads: LiveMediaUploadCommands(context: context.plainRequests, catalog: nil),
      gifUploads: LiveMediaUploadCommands(context: context.plainRequests, catalog: nil),
      videoUploads: LiveMediaUploadCommands(context: context.plainRequests, catalog: nil),
      choiceImageUploads: LiveMediaUploadCommands(context: context.plainRequests, catalog: nil),
      photoMetadata: LivePhotoMetadata(context: context.requests, catalog: nil))
  }

  public func makeMediaSavingAdapters(context: ServiceBackendContext) -> MediaSavingBackendAdapters
  {
    MediaSavingBackendAdapters(
      files: DeferredFileDownloader { try URLSessionFileDownloader() },
      photos: SystemPhotoLibrary())
  }
}
