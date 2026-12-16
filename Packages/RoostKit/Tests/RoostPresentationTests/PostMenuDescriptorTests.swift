import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import Testing

@testable import RoostUI

@MainActor struct PostMenuDescriptorTests {
  private let owner = AccountRef(id: AccountID(userID: "me-100"), sessionGeneration: 1)

  private func makeAuthor(id: String, username: String? = "author_handle", protected: Bool? = false)
    -> UserRowModel
  {
    UserRowModel(
      id: UserIdentity(userID: id),
      name: "Author \(id)",
      username: username,
      avatar: nil,
      bio: nil,
      followers: nil,
      following: nil,
      protected: protected,
      verified: false,
      available: true)
  }

  private func makePost(
    id: String = "p-1",
    authorID: String = "other-200",
    protected: Bool? = false,
    text: String = "Menu descriptor test post.",
    media: [Media] = [],
    replyTo: PostIdentity? = nil,
    replyAuthor: UserIdentity? = nil,
    conversation: PostIdentity? = nil,
    editHistory: PostEditHistory? = nil
  ) -> PostRowModel {
    PostRowModel(
      id: PostIdentity(postID: id),
      owner: owner,
      revision: 1,
      author: makeAuthor(id: authorID, protected: protected),
      text: AttributedString(text),
      createdAt: Date(timeIntervalSince1970: 1_760_000_000),
      counts: [.likes: 5],
      media: media,
      quote: nil,
      repostedBy: nil,
      article: nil,
      available: true,
      viewer: [:],
      replyTo: replyTo,
      replyAuthor: replyAuthor,
      conversation: conversation,
      editHistory: editHistory)
  }

  private func baseContext(
    post: PostRowModel,
    recommendation: (FeedbackPosition, TimelineFeedback)? = nil,
    shownTranslation: RoostDomain.Translation? = nil,
    copyableFocalTranslation: String? = nil,
    canTranslate: Bool = true,
    canMuteConversation: Bool = false,
    conversationMuteValue: Bool? = nil,
    conversationMuteOutcome: PostActionOutcome? = nil,
    editHistoryAvailable: Bool = false,
    interactionDirectories: Set<PostInteractionDirectory> = [.quotes, .reposts, .likes],
    canSaveMedia: Bool = true,
    hasAnalytics: Bool = true,
    canReport: Bool = true,
    managementTitle: String? = "Manage post",
    hasHiddenReplies: Bool = true,
    managedConversationRoot: PostIdentity? = nil
  ) -> PostMenuContext {
    PostMenuContext(
      post: post,
      expanded: false,
      previewOnly: false,
      recommendationPosition: recommendation?.0,
      recommendationTree: recommendation?.1,
      recommendationUncertain: false,
      recommendationBusy: false,
      shownTranslation: shownTranslation,
      copyableFocalTranslation: copyableFocalTranslation,
      canTranslate: canTranslate,
      canExportPostImage: true,
      canOpenInNewWindow: true,
      canCompose: true,
      canOpenWithVideo: true,
      canDeletePost: true,
      editHistoryAvailable: editHistoryAvailable,
      interactionDirectories: interactionDirectories,
      canSaveMedia: canSaveMedia,
      sensitiveSettings: nil,
      canMuteConversation: canMuteConversation,
      conversationMuteValue: conversationMuteValue,
      conversationMuteOutcome: conversationMuteOutcome,
      conversationMuteBusy: false,
      hasAnalytics: hasAnalytics,
      canReport: canReport,
      managementTitle: managementTitle,
      hasHiddenReplies: hasHiddenReplies,
      managedConversationRoot: managedConversationRoot,
      canOpenInBrowser: true)
  }

  private func flattenIdentifiers(_ nodes: [PostMenuNode]) -> [String] {
    var result: [String] = []
    for node in nodes {
      switch node {
      case .compactPalette(let items):
        result.append(contentsOf: items.compactMap(\.identifier))
      case .item(let item):
        if let id = item.identifier { result.append(id) }
      case .submenu(_, _, let id, _, let children):
        if let id { result.append(id) }
        result.append(contentsOf: flattenIdentifiers(children))
      case .section(_, let children):
        result.append(contentsOf: flattenIdentifiers(children))
      case .infoText(_, let id):
        if let id { result.append(id) }
      case .divider:
        break
      }
    }
    return result
  }

  @Test func ownPostMenuIncludesAnalyticsLikesManagementHiddenRepliesAndDeleteLast() throws {
    let history = try #require(
      PostEditHistory(
        versions: [PostIdentity(postID: "p-0"), PostIdentity(postID: "p-1")],
        containing: PostIdentity(postID: "p-1")))
    let ownPost = makePost(
      id: "p-1", authorID: owner.id.userID, conversation: PostIdentity(postID: "p-1"),
      editHistory: history)
    let nodes = PostMenuBuilder.build(
      context: baseContext(
        post: ownPost, canMuteConversation: true, conversationMuteValue: false,
        editHistoryAvailable: true))

    // Top compact palette has Share via…, Copy link, Share as Image
    if case .compactPalette(let palette) = nodes.first {
      #expect(palette.count == 3)
      #expect(palette.last?.identifier == "post-share-image")
    } else {
      Issue.record("Expected compactPalette as first menu node")
    }

    // Delete post is always last and destructive
    if case .item(let last) = nodes.last {
      #expect(last.identifier == "delete-post")
      #expect(last.destructive)
    } else {
      Issue.record("Expected delete-post item last")
    }

    let ids = flattenIdentifiers(nodes)
    #expect(ids.contains("open-post-window"))
    #expect(ids.contains("quote"))
    #expect(ids.contains("conversation-mute-menu"))
    #expect(ids.contains("conversation-mute"))
    #expect(!ids.contains("conversation-unmute"))
    #expect(ids.contains("post-analytics"))
    #expect(ids.contains("post-interactions-menu"))
    #expect(ids.contains("post-quote-directory"))
    #expect(ids.contains("post-repost-directory"))
    #expect(ids.contains("post-like-directory"))
    #expect(ids.contains("post-edit-history"))
    #expect(ids.contains("post-management"))
    #expect(ids.contains("post-hidden-replies"))
    #expect(!ids.contains("post-report"))
    #expect(!ids.contains("post-manage-reply"))
  }

  @Test func otherUsersPostMenuShowsReportAndExcludesOwnOnlyControls() {
    let reply = makePost(
      id: "reply-9", authorID: "other-200",
      replyTo: PostIdentity(postID: "root-1"),
      replyAuthor: UserIdentity(userID: owner.id.userID),
      conversation: PostIdentity(postID: "root-1"))
    let nodes = PostMenuBuilder.build(context: baseContext(post: reply))
    let ids = flattenIdentifiers(nodes)

    #expect(ids.contains("post-report"))
    #expect(ids.contains("post-manage-reply"))
    #expect(!ids.contains("post-analytics"))
    #expect(!ids.contains("post-like-directory"))
    #expect(!ids.contains("post-management"))
    #expect(!ids.contains("post-hidden-replies"))
    #expect(!ids.contains("delete-post"))
  }

  @Test func videoPostEligibilityAndMediaSaveSubmenusMatchRules() {
    let video = Media(
      id: .remote("v1"), kind: .video,
      previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_v1.jpg")!,
      alt: nil, width: 1280, height: 720, durationMilliseconds: 10_000,
      variants: [
        MediaVariant(
          url: URL(string: "https://video.twimg.com/ext_tw_video/SYNTHETIC_v1.mp4")!,
          contentType: "video/mp4", bitrate: 832_000)
      ])
    let publicVideoPost = makePost(
      id: "pv-1", authorID: "other-200", protected: false, media: [video])
    let publicIDs = flattenIdentifiers(
      PostMenuBuilder.build(context: baseContext(post: publicVideoPost)))
    #expect(publicIDs.contains("post-video"))
    #expect(publicIDs.contains("post-save-media"))
    #expect(publicIDs.contains("media-save-all"))

    // Protected author video must NOT expose Post Video
    let protectedVideoPost = makePost(
      id: "pv-2", authorID: "other-200", protected: true, media: [video])
    let protectedIDs = flattenIdentifiers(
      PostMenuBuilder.build(context: baseContext(post: protectedVideoPost)))
    #expect(!protectedIDs.contains("post-video"))

    // Single photo exposes direct Save to Photos (no media-save-all submenu)
    let photo = Media(
      id: .remote("i1"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_i1.jpg")!,
      alt: nil, width: 800, height: 600, durationMilliseconds: nil, variants: [])
    let singlePhotoPost = makePost(id: "sp-1", authorID: "other-200", media: [photo])
    let photoIDs = flattenIdentifiers(
      PostMenuBuilder.build(context: baseContext(post: singlePhotoPost)))
    #expect(photoIDs.contains("post-save-media"))
    #expect(!photoIDs.contains("media-save-all"))
  }

  @Test func translationAndConversationMuteUnknownStatesExposeExpectedItems() {
    let post = makePost(id: "t-1", conversation: PostIdentity(postID: "t-1"))
    let shown = RoostDomain.Translation(
      sourceRevision: "rev-1", text: "Translated text", detectedSource: "ja",
      provider: RoostDomain.Translation.xProvider)
    let nodes = PostMenuBuilder.build(
      context: baseContext(
        post: post,
        shownTranslation: shown,
        copyableFocalTranslation: "Translated text",
        canTranslate: true,
        canMuteConversation: true,
        conversationMuteValue: nil,
        conversationMuteOutcome: .unknown))
    let ids = flattenIdentifiers(nodes)
    #expect(ids.contains("post-copy-text"))
    #expect(ids.contains("post-copy-translation"))
    #expect(ids.contains("post-retranslate"))
    #expect(ids.contains("conversation-mute-unknown"))
    #expect(ids.contains("post-action-unknown"))
    #expect(ids.contains("conversation-mute-retry"))
    #expect(ids.contains("conversation-unmute-retry"))
  }
}
