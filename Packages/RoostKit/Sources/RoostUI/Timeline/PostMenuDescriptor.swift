import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia

/// Framework-independent description of a post's header `···` menu and long-press context menu.
/// Both SwiftUI `TimelinePostMenuContent` and UIKit `PostMenuUIKitBuilder` render from this single
/// source of truth so item order, grouping, availability conditions, localized titles, SF Symbols,
/// destructive roles, and accessibility identifiers cannot drift.
nonisolated enum PostMenuAction: Equatable, Sendable {
  case shareVia(URL)
  case copyLink(URL)
  case shareAsImage(PostImageTranslation?)
  case openInNewWindow(PostIdentity, AccountRef)
  case reply(PostIdentity, ComposeContext)
  case quote(PostIdentity, ComposeContext)
  case saveMedia([MediaIdentity], MediaDownloadSelection?)
  case conversationMute(Bool, retryUnknown: Bool)
  case postAnalytics
  case viewInteractionDirectory(PostIdentity, PostInteractionDirectory)
  case editHistory(PostIdentity)
  case reportOnX(PostIdentity)
  case postManagement(PostIdentity, isRoot: Bool)
  case hiddenReplies(PostIdentity)
  case manageReply(root: PostIdentity, reply: PostIdentity)
  case copyText(String)
  case copyTranslation(String)
  case retranslate
  case postVideo(DraftVideoSource, ComposeContext)
  case openInBrowser(URL)
  case feedback(FeedbackPosition, key: String)
  case deletePost
}

nonisolated struct PostMenuItem: Equatable, Sendable {
  let title: String
  let systemImage: String?
  let identifier: String?
  let destructive: Bool
  let disabled: Bool
  let action: PostMenuAction

  init(
    title: String,
    systemImage: String? = nil,
    identifier: String? = nil,
    destructive: Bool = false,
    disabled: Bool = false,
    action: PostMenuAction
  ) {
    self.title = title
    self.systemImage = systemImage
    self.identifier = identifier
    self.destructive = destructive
    self.disabled = disabled
    self.action = action
  }
}

nonisolated enum PostMenuNode: Equatable, Sendable {
  case compactPalette([PostMenuItem])
  case item(PostMenuItem)
  case submenu(
    title: String,
    systemImage: String?,
    identifier: String?,
    disabled: Bool,
    children: [PostMenuNode]
  )
  case section(title: String, children: [PostMenuNode])
  case infoText(title: String, identifier: String?)
  case divider
}

/// Pure value inputs consumed by `PostMenuBuilder.build(context:)`.
nonisolated struct PostMenuContext: Sendable {
  let post: PostRowModel
  let expanded: Bool
  let previewOnly: Bool
  let recommendationPosition: FeedbackPosition?
  let recommendationTree: TimelineFeedback?
  let recommendationUncertain: Bool
  let recommendationBusy: Bool
  let shownTranslation: RoostDomain.Translation?
  let copyableFocalTranslation: String?
  let canTranslate: Bool
  let canExportPostImage: Bool
  let canOpenInNewWindow: Bool
  let canCompose: Bool
  let canOpenWithVideo: Bool
  let canDeletePost: Bool
  let editHistoryAvailable: Bool
  let interactionDirectories: Set<PostInteractionDirectory>
  let canSaveMedia: Bool
  let sensitiveSettings: SensitiveMediaSettings?
  let canMuteConversation: Bool
  let conversationMuteValue: Bool?
  let conversationMuteOutcome: PostActionOutcome?
  let conversationMuteBusy: Bool
  let hasAnalytics: Bool
  let canReport: Bool
  let managementTitle: String?
  let hasHiddenReplies: Bool
  let managedConversationRoot: PostIdentity?
  let canOpenInBrowser: Bool
}

nonisolated enum PostMenuBuilder {
  static func build(context: PostMenuContext) -> [PostMenuNode] {
    let post = context.post
    let isOwnPost = post.author?.id.userID == post.owner.id.userID
    let composeContext = ComposeContext(post)

    let exportTranslation: PostImageTranslation? = {
      guard let shown = context.shownTranslation, !shown.text.isEmpty else { return nil }
      return PostImageTranslation(
        text: shown.text,
        sourceLanguage: shown.detectedSource,
        providerName: shown.provider == RoostDomain.Translation.xProvider
          ? nil : (shown.providerDisplayName ?? shown.provider))
    }()

    var nodes: [PostMenuNode] = []

    // 1. Top compact palette: Share via…, Copy link, Share as Image
    if post.canonicalLink != nil || (context.canExportPostImage && post.available && post.id != nil)
    {
      var palette: [PostMenuItem] = []
      if let url = post.canonicalLink {
        palette.append(
          PostMenuItem(
            title: String(localized: "Share via…"),
            systemImage: "square.and.arrow.up",
            action: .shareVia(url)))
        palette.append(
          PostMenuItem(
            title: String(localized: "Copy link"),
            systemImage: "link",
            action: .copyLink(url)))
      }
      if context.canExportPostImage, post.available, post.id != nil {
        palette.append(
          PostMenuItem(
            title: String(localized: "Share as image"),
            systemImage: "photo.on.rectangle.angled",
            identifier: "post-share-image",
            action: .shareAsImage(exportTranslation)))
      }
      if !palette.isEmpty {
        nodes.append(.compactPalette(palette))
        nodes.append(.divider)
      }
    }

    // 2. Open in new window
    if context.canOpenInNewWindow, let id = post.id {
      nodes.append(
        .item(
          PostMenuItem(
            title: String(localized: "Open in new window"),
            systemImage: "rectangle.on.rectangle",
            identifier: "open-post-window",
            action: .openInNewWindow(id, post.owner))))
    }

    // 3. Reply / Quote
    if context.canCompose, let id = post.id, post.available {
      nodes.append(.divider)
      nodes.append(
        .item(
          PostMenuItem(
            title: String(localized: "Reply"),
            systemImage: "bubble.left",
            action: .reply(id, composeContext))))
      nodes.append(
        .item(
          PostMenuItem(
            title: String(localized: "Quote"),
            systemImage: "quote.bubble",
            identifier: "quote",
            action: .quote(id, composeContext))))
      nodes.append(.divider)
    }

    // 4. Media save actions
    if context.canSaveMedia, post.available,
      post.mediaAccess(settings: context.sensitiveSettings, revealed: false).canExport
    {
      nodes.append(contentsOf: mediaSaveNodes(media: post.media))
    }

    nodes.append(.divider)

    // 5. Conversation mute submenu
    if context.canMuteConversation, post.conversation != nil, post.id != nil, post.available,
      !post.readOnlyHistory
    {
      nodes.append(conversationMuteNode(context: context))
    }

    // 6. Post analytics (own post)
    if isOwnPost, post.available, !post.readOnlyHistory, context.hasAnalytics {
      nodes.append(
        .item(
          PostMenuItem(
            title: String(localized: "Post analytics"),
            systemImage: "chart.bar",
            identifier: "post-analytics",
            action: .postAnalytics)))
    }

    // 7. Post interactions submenu
    if post.available, !post.readOnlyHistory, let id = post.id {
      var dirNodes: [PostMenuNode] = []
      if context.interactionDirectories.contains(.quotes) {
        dirNodes.append(
          .item(
            PostMenuItem(
              title: String(localized: "View quotes"),
              systemImage: "quote.bubble",
              identifier: "post-quote-directory",
              action: .viewInteractionDirectory(id, .quotes))))
      }
      if context.interactionDirectories.contains(.reposts) {
        dirNodes.append(
          .item(
            PostMenuItem(
              title: String(localized: "Reposted by"),
              systemImage: "arrow.2.squarepath",
              identifier: "post-repost-directory",
              action: .viewInteractionDirectory(id, .reposts))))
      }
      if isOwnPost, context.interactionDirectories.contains(.likes) {
        dirNodes.append(
          .item(
            PostMenuItem(
              title: String(localized: "Liked by"),
              systemImage: "heart",
              identifier: "post-like-directory",
              action: .viewInteractionDirectory(id, .likes))))
      }
      if !dirNodes.isEmpty {
        nodes.append(
          .submenu(
            title: String(localized: "Post interactions"),
            systemImage: "person.2",
            identifier: "post-interactions-menu",
            disabled: false,
            children: dirNodes))
      }
    }

    // 8. Edit history
    if context.editHistoryAvailable, !post.readOnlyHistory,
      let latest = post.editHistory?.versions.last, post.available
    {
      nodes.append(
        .item(
          PostMenuItem(
            title: String(localized: "Edit history"),
            systemImage: "clock.arrow.circlepath",
            identifier: "post-edit-history",
            action: .editHistory(latest))))
    }

    // 9. Report / Post management / Hidden replies / Manage reply
    if let id = post.id, post.available {
      if context.canReport, !isOwnPost {
        nodes.append(
          .item(
            PostMenuItem(
              title: String(localized: "Report on X"),
              systemImage: "flag",
              identifier: "post-report",
              action: .reportOnX(id))))
      }
      if let title = context.managementTitle, isOwnPost {
        nodes.append(
          .item(
            PostMenuItem(
              title: title,
              systemImage: "gearshape",
              identifier: "post-management",
              action: .postManagement(id, isRoot: post.replyTo == nil))))
      }
      if context.hasHiddenReplies {
        let replyRoot: PostIdentity? = {
          if let managed = context.managedConversationRoot { return managed }
          guard post.replyAuthor?.userID == post.owner.id.userID else { return nil }
          return post.conversation
        }()
        if isOwnPost, post.replyTo == nil {
          nodes.append(
            .item(
              PostMenuItem(
                title: String(localized: "Hidden replies"),
                systemImage: "bubble.left",
                identifier: "post-hidden-replies",
                action: .hiddenReplies(id))))
        } else if let root = replyRoot, root != id, post.replyTo != nil, !isOwnPost {
          nodes.append(
            .item(
              PostMenuItem(
                title: String(localized: "Manage reply"),
                systemImage: "bubble.left",
                identifier: "post-manage-reply",
                action: .manageReply(root: root, reply: id))))
        }
      }
    }

    nodes.append(.divider)

    // 10. More sharing options submenu
    var sharingChildren: [PostMenuNode] = []
    if let text = PostTranslationCopy.originalText(for: post) {
      sharingChildren.append(
        .item(
          PostMenuItem(
            title: String(localized: "Copy text"),
            systemImage: "doc.on.doc",
            identifier: "post-copy-text",
            action: .copyText(text))))
    }
    if let translated = context.copyableFocalTranslation {
      sharingChildren.append(
        .item(
          PostMenuItem(
            title: String(localized: "Copy translation"),
            systemImage: "doc.on.doc",
            identifier: "post-copy-translation",
            action: .copyTranslation(translated))))
    }
    if context.shownTranslation != nil, !context.previewOnly, context.canTranslate {
      sharingChildren.append(
        .item(
          PostMenuItem(
            title: String(localized: "Retranslate"),
            systemImage: "arrow.clockwise",
            identifier: "post-retranslate",
            action: .retranslate)))
    }
    if let videoSource = postVideoSource(context: context, isOwnPost: isOwnPost),
      context.canOpenWithVideo
    {
      sharingChildren.append(
        .item(
          PostMenuItem(
            title: String(localized: "Post video"),
            systemImage: "square.and.arrow.up.on.square",
            identifier: "post-video",
            action: .postVideo(videoSource, composeContext))))
    }
    if let url = post.canonicalLink, context.canOpenInBrowser {
      sharingChildren.append(
        .item(
          PostMenuItem(
            title: String(localized: "Open in browser"),
            systemImage: "safari",
            action: .openInBrowser(url))))
    }
    nodes.append(
      .submenu(
        title: String(localized: "More sharing options"),
        systemImage: "ellipsis",
        identifier: "post-sharing-menu",
        disabled: false,
        children: sharingChildren))

    // 11. For You recommendation feedback section
    if let position = context.recommendationPosition, let tree = context.recommendationTree {
      let actions = tree.roots.compactMap { tree.actions[$0] }
      let feedbackItems: [PostMenuNode] = actions.map { action in
        .item(
          PostMenuItem(
            title: action.prompt,
            // X's own prompts carry no symbol; every one says "less of this", so they share one,
            // and the menu keeps a symbol on every item.
            systemImage: "hand.thumbsdown",
            identifier: "feedback-action-" + action.id,
            disabled: context.recommendationUncertain || context.recommendationBusy,
            action: .feedback(position, key: action.id)))
      }
      nodes.append(
        .section(title: String(localized: "For you feedback"), children: feedbackItems))
    }

    // 12. Delete post (always last and separated)
    if isOwnPost, context.canDeletePost, post.id != nil {
      nodes.append(.divider)
      nodes.append(
        .item(
          PostMenuItem(
            title: String(localized: "Delete post"),
            systemImage: "trash",
            identifier: "delete-post",
            destructive: true,
            action: .deletePost)))
    }

    return nodes
  }

  static func postVideoSource(context: PostMenuContext, isOwnPost: Bool) -> DraftVideoSource? {
    let post = context.post
    guard !isOwnPost, post.available, !post.readOnlyHistory, let id = post.id,
      let author = post.author, let username = author.username, author.protected == false,
      post.media.count == 1, let media = post.media.first, media.kind == .video,
      media.sourceVideo == nil,
      post.mediaAccess(settings: context.sensitiveSettings, revealed: false).isAllowed
    else { return nil }
    return DraftVideoSource(post: id, author: author.id, username: username)
  }

  private static func mediaSaveNodes(media: [Media]) -> [PostMenuNode] {
    if media.count == 1, let item = media.first, item.kind == .image {
      return [
        .item(
          PostMenuItem(
            title: String(localized: "Save to Photos"),
            systemImage: "square.and.arrow.down",
            identifier: "post-save-media",
            action: .saveMedia([item.id], .best)))
      ]
    }
    guard !media.isEmpty else { return [] }
    var children: [PostMenuNode] = [
      .item(
        PostMenuItem(
          title: String(localized: "Save all post media (\(media.count))"),
          systemImage: "square.and.arrow.down.on.square",
          identifier: "media-save-all",
          disabled: media.isEmpty,
          action: .saveMedia(media.map(\.id), nil)))
    ]
    let videos = media.filter { $0.kind == .video }
    if !videos.isEmpty, videos.count != media.count {
      children.append(
        .item(
          PostMenuItem(
            title: String(localized: "Save post videos only (\(videos.count))"),
            systemImage: "video",
            identifier: "media-save-videos",
            action: .saveMedia(videos.map(\.id), nil))))
    }
    // Each item is "Media n" with its kind's symbol: a photo saves at once, a video or GIF
    // opens its quality choices.
    for (index, item) in media.enumerated() {
      if item.kind == .video || item.kind == .animatedGIF {
        children.append(
          .submenu(
            title: String(localized: "Media \(index + 1)"),
            systemImage: item.kind == .video ? "video" : "photo.on.rectangle",
            identifier: nil,
            disabled: false,
            children: videoSaveNodes(media: item)))
      } else {
        children.append(
          .item(
            PostMenuItem(
              title: String(localized: "Media \(index + 1)"),
              systemImage: "photo",
              action: .saveMedia([item.id], .best))))
      }
    }
    return [
      .submenu(
        title: String(localized: "Save media"),
        systemImage: "square.and.arrow.down",
        identifier: "post-save-media",
        disabled: false,
        children: children)
    ]
  }

  static func videoSaveNodes(
    media: Media,
    access: MediaAccess = MediaAccess(warning: nil, isRevealed: false)
  ) -> [PostMenuNode] {
    guard access.canRequestDownload(media) else {
      return [
        .infoText(
          title: String(localized: "This media is hidden or unavailable."),
          identifier: "media-download-not-allowed")
      ]
    }
    var children: [PostMenuNode] = [
      .item(
        PostMenuItem(
          title: String(localized: "Best available quality"),
          action: .saveMedia([media.id], .best)))
    ]
    for (index, option) in MediaSavePlanner.videoOptions(media).enumerated() {
      let quality = QualityEstimate(candidate: option)
      let label: String
      if option.container == .hls {
        label = String(localized: "HLS video")
      } else if let edge = quality.shortEdge {
        label = String(localized: "\(edge)p MP4")
      } else if let bitrate = quality.bitrate {
        let kbps = bitrate / 1_000
        label = String(localized: "MP4 · \(kbps) kbps")
      } else {
        label = String(localized: "Video file \(index + 1)")
      }
      children.append(
        .item(
          PostMenuItem(
            title: label,
            action: .saveMedia([media.id], .video(option.variant.url)))))
    }
    return children
  }

  private static func conversationMuteNode(context: PostMenuContext) -> PostMenuNode {
    let known = context.conversationMuteValue
    let unknown = context.conversationMuteOutcome == .unknown
    var children: [PostMenuNode] = []
    if known == nil {
      children.append(
        .infoText(
          title: String(localized: "Conversation mute status unknown"),
          identifier: "conversation-mute-unknown"))
    }
    if known != true {
      children.append(
        .item(
          PostMenuItem(
            title: String(localized: "Mute this conversation"),
            identifier: "conversation-mute",
            disabled: unknown,
            action: .conversationMute(true, retryUnknown: false))))
    }
    if known != false {
      children.append(
        .item(
          PostMenuItem(
            title: String(localized: "Unmute this conversation"),
            identifier: "conversation-unmute",
            disabled: unknown,
            action: .conversationMute(false, retryUnknown: false))))
    }
    if let outcome = context.conversationMuteOutcome {
      switch outcome {
      case .confirmed:
        break
      case .notSent:
        children.append(
          .infoText(title: String(localized: "Not sent"), identifier: "post-action-not-sent"))
      case .refused(let codes):
        let codeText = codes.map(String.init).joined(separator: ", ")
        children.append(
          .infoText(
            title: String(localized: "X refused this change (\(codeText))."),
            identifier: "post-action-refused"))
      case .unknown:
        children.append(
          .infoText(
            title: String(localized: "Result unknown. Check before trying again."),
            identifier: "post-action-unknown"))
      }
    }
    if unknown {
      children.append(
        .item(
          PostMenuItem(
            title: String(localized: "Retry muting conversation"),
            identifier: "conversation-mute-retry",
            action: .conversationMute(true, retryUnknown: true))))
      children.append(
        .item(
          PostMenuItem(
            title: String(localized: "Retry unmuting conversation"),
            identifier: "conversation-unmute-retry",
            action: .conversationMute(false, retryUnknown: true))))
    }
    return .submenu(
      title: String(localized: "Conversation notifications"),
      systemImage: "bell.slash",
      identifier: "conversation-mute-menu",
      disabled: context.conversationMuteBusy,
      children: children)
  }
}
