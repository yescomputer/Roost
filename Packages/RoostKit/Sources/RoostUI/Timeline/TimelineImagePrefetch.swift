import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// Display and access inputs required to derive the exact `ImageRequest`s a timeline row will
/// issue when rendered, independent of UIKit.
nonisolated struct TimelineRowImageContext: Equatable, Sendable {
  let containerWidth: CGFloat
  let scale: CGFloat
  let density: ReadingDensity
  let imageQuality: ImageQualityPreference
  let environment: MediaEnvironment
  let isAccessibilitySize: Bool
  let sensitiveSettings: SensitiveMediaSettings?

  init(
    containerWidth: CGFloat,
    scale: CGFloat,
    density: ReadingDensity,
    imageQuality: ImageQualityPreference,
    environment: MediaEnvironment,
    isAccessibilitySize: Bool,
    sensitiveSettings: SensitiveMediaSettings? = nil
  ) {
    self.containerWidth = containerWidth
    self.scale = scale
    self.density = density
    self.imageQuality = imageQuality
    self.environment = environment
    self.isAccessibilitySize = isAccessibilitySize
    self.sensitiveSettings = sensitiveSettings
  }
}

/// Request identity used to match prefetch requests against displayed row requests and to share
/// cache/decode entries across priorities (ignores `priority`, preserves resource, access,
/// resolved quality, display-bucketed `maximumDimension`, and cache policy).
nonisolated struct TimelineImagePrefetchKey: Hashable, Sendable {
  let resource: RoostMedia.ImageResource
  let access: ImageAccess
  let quality: ImageQuality
  let maximumDimension: Int
  let cachePolicy: ImageCachePolicy

  init(_ request: ImageRequest) {
    let identity = request.identity
    self.resource = identity.resource
    self.access = identity.access
    self.quality = identity.quality
    self.maximumDimension = identity.maximumDimension
    self.cachePolicy = identity.cachePolicy
  }
}

/// Single UIKit-free source of truth for row image requests shared by both rendered row views and
/// `UICollectionViewDataSourcePrefetching`, ensuring prefetched entries hit the exact same
/// `ImageLoader` memory/disk cache keys and `ImageDecodeCoordinator` decode jobs.
enum TimelineImageRequestPlanner {
  nonisolated enum Priority: Equatable, Sendable {
    case interactive
    case prefetch
  }

  static let notificationParticipantAvatarDiameter: CGFloat = 24
  static let profileMediaGridDimension: Int = 600
  /// Upper bound on media items prefetched per post (covers the active carousel item plus the
  /// peeking next item, or the first two items in a vertical accessibility stack).
  static let maximumPrefetchedMediaPerPost: Int = 2

  // MARK: - Atomic Component Request Builders (Shared With Views)

  static func avatarRequest(
    url: URL?,
    diameter: CGFloat = ReadingStyle.avatar,
    owner: AccountRef,
    environment: MediaEnvironment,
    scale: CGFloat,
    priority: Priority = .interactive
  ) -> ImageRequest? {
    guard let url, let resource = try? ImageVariantResolver.resolve(url) else { return nil }
    return ImageRequest(
      resource: resource,
      access: .account(owner),
      environment: environment,
      maximumDimension: max(1, Int(diameter * max(1, scale))),
      priority: priority == .prefetch
        ? ImageRequest.backgroundPriority : ImageRequest.interactivePriority)
  }

  static func postMediaRequest(
    media: Media,
    resource: RoostMedia.ImageResource? = nil,
    columnWidth: CGFloat,
    owner: AccountRef,
    imageQuality: ImageQualityPreference,
    environment: MediaEnvironment,
    scale: CGFloat,
    halfWidth: Bool = false,
    priority: Priority = .interactive
  ) -> ImageRequest? {
    guard
      let resolved = resource ?? media.previewURL.flatMap({ try? ImageVariantResolver.resolve($0) })
    else { return nil }
    let width = halfWidth ? columnWidth / 2 : columnWidth
    return ImageRequest(
      resource: resolved,
      access: .account(owner),
      preference: imageQuality,
      environment: environment,
      maximumDimension: ImageRequest.displayDimension(width * max(1, scale)),
      priority: priority == .prefetch
        ? ImageRequest.backgroundPriority : ImageRequest.interactivePriority)
  }

  static func quoteMediaRequest(
    media: Media,
    hasSideThumbnail: Bool,
    columnWidth: CGFloat,
    owner: AccountRef,
    imageQuality: ImageQualityPreference,
    environment: MediaEnvironment,
    scale: CGFloat,
    priority: Priority = .interactive
  ) -> ImageRequest? {
    guard let url = media.previewURL, let resource = try? ImageVariantResolver.resolve(url) else {
      return nil
    }
    let effectiveScale = max(1, scale)
    let fullWidthDimension = ImageRequest.displayDimension(columnWidth * effectiveScale)
    let maximumDimension: Int
    if hasSideThumbnail {
      maximumDimension = TimelineQuoteCard.thumbnailDecodeDimension(
        for: media, scale: effectiveScale, fullWidthDimension: fullWidthDimension)
    } else {
      maximumDimension = fullWidthDimension
    }
    return ImageRequest(
      resource: resource,
      access: .account(owner),
      preference: imageQuality,
      environment: environment,
      maximumDimension: maximumDimension,
      priority: priority == .prefetch
        ? ImageRequest.backgroundPriority : ImageRequest.interactivePriority)
  }

  static func cardImageRequest(
    image: PostCard.Image,
    resource: RoostMedia.ImageResource? = nil,
    dimension: CGFloat,
    owner: AccountRef,
    imageQuality: ImageQualityPreference,
    environment: MediaEnvironment,
    scale: CGFloat,
    priority: Priority = .interactive
  ) -> ImageRequest? {
    guard let resolved = resource ?? (try? ImageVariantResolver.resolve(image.url)) else {
      return nil
    }
    return ImageRequest(
      resource: resolved,
      access: .account(owner),
      preference: imageQuality,
      environment: environment,
      maximumDimension: ImageRequest.displayDimension(dimension * max(1, scale), limit: 2048),
      priority: priority == .prefetch
        ? ImageRequest.backgroundPriority : ImageRequest.interactivePriority)
  }

  static func profileMediaGridRequest(
    media: Media,
    owner: AccountRef,
    environment: MediaEnvironment,
    priority: Priority = .interactive
  ) -> ImageRequest? {
    guard let url = media.previewURL, let resource = try? ImageVariantResolver.resolve(url) else {
      return nil
    }
    return ImageRequest(
      resource: resource,
      access: .account(owner),
      environment: environment,
      maximumDimension: profileMediaGridDimension,
      priority: priority == .prefetch
        ? ImageRequest.backgroundPriority : ImageRequest.interactivePriority)
  }

  // MARK: - Row & Post First-Screen Prefetch Planning

  static func requests(
    for row: TimelineEntryRow,
    query: QueryIdentity,
    account: AccountRef,
    mediaGrid: Bool,
    section: TimelineRowSection = .full,
    revealedPosts: Set<String> = [],
    isMediaWarningRevealed: (_ childID: String, _ postID: PostIdentity?) -> Bool = { _, _ in false
    },
    selectedCarouselMedia: (_ childID: String, _ postID: PostIdentity?) -> MediaIdentity? = {
      _, _ in
      nil
    },
    context: TimelineRowImageContext,
    priority: Priority = .prefetch
  ) -> [ImageRequest] {
    guard context.containerWidth.isFinite, context.containerWidth > 0 else { return [] }

    let allChildren = Array(row.renderingChildren)
    let displayedChildren: [TimelineRenderingChild]
    switch section {
    case .full:
      displayedChildren = allChildren
    case .articleHeader(let focalIndex):
      displayedChildren =
        focalIndex >= 0 && focalIndex < allChildren.count
        ? Array(allChildren[0...focalIndex]) : allChildren
    case .articleTail(let focalIndex):
      displayedChildren =
        focalIndex >= 0 && focalIndex < allChildren.count
        ? Array(allChildren[focalIndex..<allChildren.count]) : allChildren
    }

    var output: [ImageRequest] = []
    var seen: Set<TimelineImagePrefetchKey> = []

    func appendUnique(_ request: ImageRequest?) {
      guard let request else { return }
      let key = TimelineImagePrefetchKey(request)
      if seen.insert(key).inserted {
        output.append(request)
      }
    }

    for rendered in displayedChildren {
      let child = rendered.child
      let childPostSection: TimelinePostSection =
        switch section {
        case .full: .full
        case .articleHeader(let focalIndex):
          rendered.index == focalIndex ? .articleHeader : .full
        case .articleTail(let focalIndex):
          rendered.index == focalIndex ? .articleTail : .full
        }

      switch child.content {
      case .post(let post):
        let expanded = query.timeline == .post && post.id?.postID == query.owner
        let postRequests = requests(
          for: post,
          expanded: expanded,
          section: childPostSection,
          mediaGrid: mediaGrid,
          revealedPosts: revealedPosts,
          mediaWarningRevealed: isMediaWarningRevealed(child.id, post.id),
          selectedCarouselMedia: selectedCarouselMedia(child.id, post.id),
          context: context,
          priority: priority)
        for request in postRequests { appendUnique(request) }

      case .user(let user):
        let isOwner =
          (query.timeline == .user && user.id.userID == query.owner)
          || (query.timeline == .userName && user.username != nil && query.owner != nil
            && user.username!.caseInsensitiveCompare(query.owner!) == .orderedSame)
        if !isOwner {
          appendUnique(
            avatarRequest(
              url: user.avatar, diameter: ReadingStyle.avatar, owner: account,
              environment: context.environment, scale: context.scale, priority: priority))
        }

      case .notification(let notification):
        let people = notification.actors.filter(\.available)
        if let first = people.first {
          appendUnique(
            avatarRequest(
              url: first.avatar, diameter: ReadingStyle.avatar, owner: account,
              environment: context.environment, scale: context.scale, priority: priority))
        }
        for actor in people.dropFirst().prefix(3) {
          appendUnique(
            avatarRequest(
              url: actor.avatar, diameter: notificationParticipantAvatarDiameter, owner: account,
              environment: context.environment, scale: context.scale, priority: priority))
        }

      default:
        break
      }
    }

    return output
  }

  static func requests(
    for post: PostRowModel,
    expanded: Bool,
    section: TimelinePostSection = .full,
    mediaGrid: Bool = false,
    revealedPosts: Set<String> = [],
    mediaWarningRevealed: Bool = false,
    selectedCarouselMedia: MediaIdentity? = nil,
    context: TimelineRowImageContext,
    priority: Priority = .prefetch
  ) -> [ImageRequest] {
    guard context.containerWidth.isFinite, context.containerWidth > 0, post.available else {
      return []
    }
    // Filtered and collapsed posts display only a hidden notice; do not prefetch their images.
    if post.filtered != nil, let id = post.id, !revealedPosts.contains(id.postID) {
      return []
    }

    let mediaAllowed = post.mediaAccess(
      settings: context.sensitiveSettings, revealed: mediaWarningRevealed
    ).isAllowed

    if mediaGrid {
      guard post.filtered == nil, mediaAllowed, let first = post.readingMedia.first else {
        return []
      }
      if let request = profileMediaGridRequest(
        media: first, owner: post.owner, environment: context.environment, priority: priority)
      {
        return [request]
      }
      return []
    }

    let hasAvatarColumn = post.author != nil && !context.isAccessibilitySize && !expanded
    let columnWidth = TimelinePostView.estimatedContentWidth(
      containerWidth: context.containerWidth,
      hasAvatarColumn: hasAvatarColumn,
      density: context.density,
      previewOnly: false)

    var output: [ImageRequest] = []
    var seen: Set<TimelineImagePrefetchKey> = []

    func appendUnique(_ request: ImageRequest?) {
      guard let request else { return }
      let key = TimelineImagePrefetchKey(request)
      if seen.insert(key).inserted {
        output.append(request)
      }
    }

    if section != .articleTail {
      appendUnique(
        avatarRequest(
          url: post.author?.avatar, diameter: ReadingStyle.avatar, owner: post.owner,
          environment: context.environment, scale: context.scale, priority: priority))

      if let card = post.card,
        let cardRequest = linkCardPrefetchRequest(
          card: card,
          compact: post.quote != nil && !expanded,
          columnWidth: columnWidth,
          owner: post.owner,
          context: context,
          priority: priority)
      {
        appendUnique(cardRequest)
      }
    }

    if section == .articleHeader {
      if mediaAllowed, let cover = post.article?.body?.cover {
        appendUnique(
          postMediaRequest(
            media: cover, columnWidth: columnWidth, owner: post.owner,
            imageQuality: context.imageQuality, environment: context.environment,
            scale: context.scale, priority: priority))
      }
    }

    if section != .articleHeader {
      if mediaAllowed, !post.media.isEmpty {
        for media in firstScreenMedia(
          in: post.media,
          selectedCarouselMedia: selectedCarouselMedia,
          isAccessibilitySize: context.isAccessibilitySize)
        {
          appendUnique(
            postMediaRequest(
              media: media, columnWidth: columnWidth, owner: post.owner,
              imageQuality: context.imageQuality, environment: context.environment,
              scale: context.scale, priority: priority))
        }
      }

      if let quote = post.quote, quote.available {
        if quote.author != nil || quote.authorAvatar != nil {
          appendUnique(
            avatarRequest(
              url: quote.authorAvatar, diameter: TimelinePostView.quoteAvatar, owner: post.owner,
              environment: context.environment, scale: context.scale, priority: priority))
        }
        let quoteAccess = quote.mediaAccess(settings: context.sensitiveSettings)
        if quoteAccess.isAllowed, let quoteMedia = quote.media.first {
          let bodyKind = TimelinePostView.quoteBody(available: quote.available, text: quote.text)
          let hasSideThumbnail = bodyKind == .text && !context.isAccessibilitySize
          appendUnique(
            quoteMediaRequest(
              media: quoteMedia, hasSideThumbnail: hasSideThumbnail, columnWidth: columnWidth,
              owner: post.owner, imageQuality: context.imageQuality,
              environment: context.environment, scale: context.scale, priority: priority))
        }
      }
    }

    return output
  }

  static func requests(
    forArticleBlock block: ArticleBlock,
    post: PostRowModel,
    mediaWarningRevealed: Bool,
    context: TimelineRowImageContext,
    priority: Priority = .prefetch
  ) -> [ImageRequest] {
    guard context.containerWidth.isFinite, context.containerWidth > 0, post.available,
      !block.media.isEmpty
    else { return [] }
    guard
      post.mediaAccess(settings: context.sensitiveSettings, revealed: mediaWarningRevealed)
        .isAllowed
    else { return [] }

    let columnWidth = TimelinePostView.estimatedContentWidth(
      containerWidth: context.containerWidth,
      hasAvatarColumn: false,
      density: context.density,
      previewOnly: false)

    var output: [ImageRequest] = []
    var seen: Set<TimelineImagePrefetchKey> = []
    for media in block.media.prefix(maximumPrefetchedMediaPerPost) {
      if let request = postMediaRequest(
        media: media, columnWidth: columnWidth, owner: post.owner,
        imageQuality: context.imageQuality, environment: context.environment,
        scale: context.scale, priority: priority)
      {
        let key = TimelineImagePrefetchKey(request)
        if seen.insert(key).inserted {
          output.append(request)
        }
      }
    }
    return output
  }

  private static func firstScreenMedia(
    in media: [Media],
    selectedCarouselMedia: MediaIdentity?,
    isAccessibilitySize: Bool
  ) -> [Media] {
    guard media.count > 1 else { return media }
    if !isAccessibilitySize,
      let selectedID = selectedCarouselMedia,
      let selectedIndex = media.firstIndex(where: { $0.id == selectedID })
    {
      var picked: [Media] = [media[selectedIndex]]
      let nextIndex = selectedIndex + 1
      if nextIndex < media.count, picked.count < maximumPrefetchedMediaPerPost {
        picked.append(media[nextIndex])
      }
      return picked
    }
    return Array(media.prefix(maximumPrefetchedMediaPerPost))
  }

  private static func linkCardPrefetchRequest(
    card: PostCard,
    compact: Bool,
    columnWidth: CGFloat,
    owner: AccountRef,
    context: TimelineRowImageContext,
    priority: Priority
  ) -> ImageRequest? {
    guard card.kind != .poll, let url = PostCardView.destination(card), let image = card.image
    else {
      return nil
    }
    let informative: Bool
    if case .unknown = card.kind { informative = false } else { informative = true }
    guard
      informative || url.host?.lowercased() != "t.co" || card.title?.isEmpty == false
        || card.summary?.isEmpty == false
    else { return nil }

    let shownKind: PostCard.Kind =
      compact && card.kind == .summaryLargeImage ? .summary : card.kind
    let dimension: CGFloat
    switch shownKind {
    case .summary:
      dimension = 72
    case .summaryLargeImage, .broadcast:
      dimension = columnWidth
    case .unknown, .poll, .audioSpace:
      return nil
    }
    return cardImageRequest(
      image: image, dimension: dimension, owner: owner, imageQuality: context.imageQuality,
      environment: context.environment, scale: context.scale, priority: priority)
  }
}

/// UIKit-free per-item-identity prefetch task tracker.
///
/// Keyed strictly by `TimelineListItemID` and `TimelineImagePrefetchKey` (never by array index or
/// `IndexPath`) so list insertions, deletions, and reorders never cancel another item's images.
/// Shared resources (such as an author avatar appearing in multiple prefetched rows) remain active
/// until the last prefetched item referencing that resource cancels.
@MainActor final class TimelineImagePrefetcher {
  private var itemKeys: [TimelineListItemID: Set<TimelineImagePrefetchKey>] = [:]
  private var keyHolders: [TimelineImagePrefetchKey: Set<TimelineListItemID>] = [:]
  private var activeTasks: [TimelineImagePrefetchKey: Task<Void, Never>] = [:]
  private var activeAccount: AccountRef?
  private var activeLoaderID: ObjectIdentifier?
  private var generation: UInt64 = 0

  deinit {
    for task in activeTasks.values { task.cancel() }
  }

  var prefetchedItemIDs: Set<TimelineListItemID> { Set(itemKeys.keys) }
  var activeTaskCount: Int { activeTasks.count }
  var trackedResourceKeys: Set<TimelineImagePrefetchKey> { Set(keyHolders.keys) }

  func prefetch(
    items: [(itemID: TimelineListItemID, requests: [ImageRequest])],
    account: AccountRef,
    loader: any ImageLoading
  ) {
    let loaderID = ObjectIdentifier(loader)
    if activeAccount != account || activeLoaderID != loaderID {
      cancelAll()
      activeAccount = account
      activeLoaderID = loaderID
    }

    for (itemID, rawRequests) in items {
      let filtered = rawRequests.filter { request in
        switch request.access {
        case .publicResource: true
        case .account(let owner): owner == account
        }
      }
      var desiredByKey: [TimelineImagePrefetchKey: ImageRequest] = [:]
      var desiredKeys: Set<TimelineImagePrefetchKey> = []
      for request in filtered {
        let key = TimelineImagePrefetchKey(request)
        if desiredKeys.insert(key).inserted {
          desiredByKey[key] = request
        }
      }

      let previousKeys = itemKeys[itemID] ?? []
      let removedKeys = previousKeys.subtracting(desiredKeys)
      for key in removedKeys {
        releaseHolder(itemID, for: key)
      }

      if desiredKeys.isEmpty {
        itemKeys.removeValue(forKey: itemID)
        continue
      }

      itemKeys[itemID] = desiredKeys
      let addedKeys = desiredKeys.subtracting(previousKeys)
      for key in addedKeys {
        keyHolders[key, default: []].insert(itemID)
        if activeTasks[key] == nil, let request = desiredByKey[key] {
          let expectedGeneration = generation
          activeTasks[key] = Task { @MainActor [weak self, loader] in
            _ = try? await loader.load(request)
            self?.finishTask(for: key, generation: expectedGeneration)
          }
        }
      }
    }
  }

  func cancel(items: [TimelineListItemID]) {
    for itemID in items {
      guard let keys = itemKeys.removeValue(forKey: itemID) else { continue }
      for key in keys {
        releaseHolder(itemID, for: key)
      }
    }
  }

  func reconcile(
    validItems: Set<TimelineListItemID>,
    account: AccountRef,
    loader: any ImageLoading
  ) {
    let loaderID = ObjectIdentifier(loader)
    if activeAccount != account || activeLoaderID != loaderID {
      cancelAll()
      activeAccount = account
      activeLoaderID = loaderID
      return
    }
    let stale = itemKeys.keys.filter { !validItems.contains($0) }
    if !stale.isEmpty {
      cancel(items: stale)
    }
  }

  func cancelAll() {
    generation &+= 1
    let tasks = Array(activeTasks.values)
    activeTasks.removeAll()
    itemKeys.removeAll()
    keyHolders.removeAll()
    for task in tasks {
      task.cancel()
    }
  }

  private func releaseHolder(_ itemID: TimelineListItemID, for key: TimelineImagePrefetchKey) {
    guard var holders = keyHolders[key] else { return }
    holders.remove(itemID)
    if holders.isEmpty {
      keyHolders.removeValue(forKey: key)
      activeTasks.removeValue(forKey: key)?.cancel()
    } else {
      keyHolders[key] = holders
    }
  }

  private func finishTask(for key: TimelineImagePrefetchKey, generation expectedGeneration: UInt64)
  {
    guard generation == expectedGeneration else { return }
    activeTasks.removeValue(forKey: key)
  }
}
