import Foundation
import Observation
import RoostAppleBridges
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostText
import SwiftUI

/// Stable reference box holding presentation triggers raised from `TimelinePostMenuContent` back
/// to its owning `TimelinePostView`, so the menu view keeps value-equatable inputs without closure
/// or binding churn.
@MainActor @Observable final class TimelinePostMenuState: Equatable, LazyStateInitializable {
  var quickSave: MediaSavePresentation?
  var showsAnalytics = false
  var confirmingDelete = false

  nonisolated static func == (lhs: TimelinePostMenuState, rhs: TimelinePostMenuState) -> Bool {
    lhs === rhs
  }
}

/// Shared menu items for a post's header `Menu` and long-press `.contextMenu`.
/// Renders the UIKit-free `PostMenuBuilder` descriptor so SwiftUI and UIKit menus share one
/// source of truth for items, order, grouping, availability, and identifiers.
struct TimelinePostMenuContent: View, Equatable {
  let post: PostRowModel
  let expanded: Bool
  let previewOnly: Bool
  let recommendationFeedback: PostRecommendationFeedback?
  let shownTranslation: RoostDomain.Translation?
  let copyableFocalTranslation: String?
  let canTranslate: Bool
  let translation: PostTranslationModel
  let menuState: TimelinePostMenuState

  @Environment(\.readingServices) private var services
  @Environment(\.postActions) private var actions
  @Environment(\.postContext.focalPostTranslation) private var focalTranslation
  @Environment(\.postContext.managedConversationRoot) private var managedConversationRoot
  @Environment(\.openRoute) private var openRoute

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.post == rhs.post
      && lhs.expanded == rhs.expanded
      && lhs.previewOnly == rhs.previewOnly
      && lhs.recommendationFeedback == rhs.recommendationFeedback
      && lhs.shownTranslation == rhs.shownTranslation
      && lhs.copyableFocalTranslation == rhs.copyableFocalTranslation
      && lhs.canTranslate == rhs.canTranslate
      && lhs.translation === rhs.translation
      && lhs.menuState === rhs.menuState
  }

  private var exportPostImage: PostImageExportAction? { actions.exportPostImage }
  private var compose: ComposeOpener? { actions.compose }
  private var deletePost: DeletePostAction? { actions.deletePost }
  private var editHistoryAvailable: Bool { actions.editHistoryAvailable }
  private var postInteractionDirectories: Set<PostInteractionDirectory> {
    actions.interactionDirectories
  }
  private var mediaSaver: MediaSaver? { services.mediaSaver }
  private var mediaSaveFeedback: MediaSaveFeedback? { actions.mediaSaveFeedback }
  private var mediaOperations: MediaOperations? { services.mediaOperations }
  private var nativeActions: PostActionsModel? { actions.native }
  private var sensitiveSettings: SensitiveMediaSettingsModel? { services.sensitiveMediaSettings }
  private var postManagementPresentation: PostManagementPresentation? {
    actions.managementPresentation
  }
  private var hiddenReplyPresentation: HiddenReplyPresentation? { actions.hiddenReplyPresentation }
  private var postReportPresentation: PostReportPresentation? { actions.reportPresentation }
  #if canImport(UIKit)
    private var browser: BrowserOpener? { actions.browserOpener }
  #endif

  private var menuContext: PostMenuContext {
    let conversation = post.conversation
    let muteAvailable =
      nativeActions?.canMute == true && nativeActions?.owner == post.owner && conversation != nil
    let muteState = conversation.flatMap { nativeActions?.muteState($0) }
    let muteValue = muteAvailable ? nativeActions?.muteValue(post) : nil
    let muteBusy = conversation.map { nativeActions?.isBusy($0) == true } ?? false
    let feedbackState = recommendationFeedback.flatMap { $0.model.state(at: $0.position) }
    let feedbackBusy = recommendationFeedback.map { $0.model.isBusy($0.position) } ?? false
    #if canImport(UIKit)
      let canOpenInBrowser = browser != nil
    #else
      let canOpenInBrowser = true
    #endif
    return PostMenuContext(
      post: post,
      expanded: expanded,
      previewOnly: previewOnly,
      recommendationPosition: recommendationFeedback?.position,
      recommendationTree: recommendationFeedback?.tree,
      recommendationUncertain: feedbackState?.uncertain == true,
      recommendationBusy: feedbackBusy,
      shownTranslation: shownTranslation,
      copyableFocalTranslation: copyableFocalTranslation,
      canTranslate: canTranslate,
      canExportPostImage: exportPostImage != nil,
      canOpenInNewWindow: actions.postWindowOpener != nil,
      canCompose: compose != nil,
      canOpenWithVideo: compose?.openWithVideo != nil,
      canDeletePost: deletePost != nil,
      editHistoryAvailable: editHistoryAvailable,
      interactionDirectories: postInteractionDirectories,
      canSaveMedia: mediaSaver != nil,
      sensitiveSettings: sensitiveSettings?.settings(for: post.owner),
      canMuteConversation: muteAvailable,
      conversationMuteValue: muteValue,
      conversationMuteOutcome: muteState?.result?.outcome,
      conversationMuteBusy: muteBusy,
      hasAnalytics: nativeActions?.analytics != nil,
      canReport: postReportPresentation != nil,
      managementTitle: postManagementPresentation?.title(isRoot: post.replyTo == nil),
      hasHiddenReplies: hiddenReplyPresentation != nil,
      managedConversationRoot: managedConversationRoot,
      canOpenInBrowser: canOpenInBrowser)
  }

  var body: some View {
    let nodes = PostMenuBuilder.build(context: menuContext)
    renderNodes(nodes)
      .task(id: muteRestoreKey) {
        if let model = nativeActions, model.canMute, model.owner == post.owner,
          post.conversation != nil, post.id != nil, post.available, !post.readOnlyHistory
        {
          await model.restoreMute(post)
        }
      }
  }

  private struct MuteRestoreKey: Equatable {
    let conversation: PostIdentity?
    let value: Bool?
    let version: PostProjectionVersion?
  }

  private var muteRestoreKey: MuteRestoreKey {
    MuteRestoreKey(
      conversation: post.conversation,
      value: post.conversationMuted,
      version: post.conversationMuteReadVersion)
  }

  @ViewBuilder private func renderNodes(_ nodes: [PostMenuNode]) -> some View {
    ForEach(Array(nodes.enumerated()), id: \.offset) { _, node in
      renderTopNode(node)
    }
  }

  @ViewBuilder private func renderTopNode(_ node: PostMenuNode) -> some View {
    switch node {
    case .divider:
      Divider()
    case .compactPalette(let items):
      ControlGroup {
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
          renderItem(item)
        }
      }
      .controlGroupStyle(.compactMenu)
    case .item(let item):
      renderItem(item)
    case .submenu(let title, let image, let identifier, let disabled, let children):
      if let identifier {
        ReadingMenu {
          ForEach(Array(children.enumerated()), id: \.offset) { _, child in
            renderSubmenuNode(child)
          }
        } label: {
          if let image {
            Label(title, systemImage: image)
          } else {
            Text(verbatim: title)
          }
        }
        .disabled(disabled)
        .accessibilityIdentifier(identifier)
      } else {
        ReadingMenu {
          ForEach(Array(children.enumerated()), id: \.offset) { _, child in
            renderSubmenuNode(child)
          }
        } label: {
          if let image {
            Label(title, systemImage: image)
          } else {
            Text(verbatim: title)
          }
        }
        .disabled(disabled)
      }
    case .section(let title, let children):
      Section(title) {
        ForEach(Array(children.enumerated()), id: \.offset) { _, child in
          renderLeafNode(child)
        }
      }
    case .infoText(let title, let identifier):
      renderInfoText(title: title, identifier: identifier)
    }
  }

  @ViewBuilder private func renderSubmenuNode(_ node: PostMenuNode) -> some View {
    switch node {
    case .divider:
      Divider()
    case .compactPalette(let items):
      ForEach(Array(items.enumerated()), id: \.offset) { _, item in
        renderItem(item)
      }
    case .item(let item):
      renderItem(item)
    case .submenu(let title, let image, let identifier, let disabled, let children):
      if let identifier {
        ReadingMenu {
          ForEach(Array(children.enumerated()), id: \.offset) { _, child in
            renderLeafNode(child)
          }
        } label: {
          if let image {
            Label(title, systemImage: image)
          } else {
            Text(verbatim: title)
          }
        }
        .disabled(disabled)
        .accessibilityIdentifier(identifier)
      } else {
        ReadingMenu {
          ForEach(Array(children.enumerated()), id: \.offset) { _, child in
            renderLeafNode(child)
          }
        } label: {
          if let image {
            Label(title, systemImage: image)
          } else {
            Text(verbatim: title)
          }
        }
        .disabled(disabled)
      }
    case .section(let title, let children):
      Section(title) {
        ForEach(Array(children.enumerated()), id: \.offset) { _, child in
          renderLeafNode(child)
        }
      }
    case .infoText(let title, let identifier):
      renderInfoText(title: title, identifier: identifier)
    }
  }

  @ViewBuilder private func renderLeafNode(_ node: PostMenuNode) -> some View {
    switch node {
    case .divider:
      Divider()
    case .item(let item):
      renderItem(item)
    case .infoText(let title, let identifier):
      renderInfoText(title: title, identifier: identifier)
    case .compactPalette, .submenu, .section:
      EmptyView()
    }
  }

  @ViewBuilder private func renderInfoText(title: String, identifier: String?) -> some View {
    if let identifier {
      Text(verbatim: title)
        .accessibilityIdentifier(identifier)
    } else {
      Text(verbatim: title)
    }
  }

  @ViewBuilder private func renderItem(_ item: PostMenuItem) -> some View {
    switch item.action {
    case .shareVia(let url):
      ShareLink(item: url) {
        Label(item.title, systemImage: item.systemImage ?? "square.and.arrow.up")
      }
    case .openInBrowser(let url):
      #if canImport(UIKit)
        Button {
          perform(item.action)
        } label: {
          if let image = item.systemImage {
            Label(item.title, systemImage: image)
          } else {
            Text(verbatim: item.title)
          }
        }
        .disabled(item.disabled)
      #else
        Link(destination: url) {
          Label(item.title, systemImage: item.systemImage ?? "safari")
        }
      #endif
    default:
      let button = Button(role: item.destructive ? .destructive : nil) {
        perform(item.action)
      } label: {
        if let image = item.systemImage {
          Label(item.title, systemImage: image)
        } else {
          Text(verbatim: item.title)
        }
      }
      .disabled(item.disabled)
      if let identifier = item.identifier {
        button.accessibilityIdentifier(identifier)
      } else {
        button
      }
    }
  }

  private func perform(_ action: PostMenuAction) {
    switch action {
    case .shareVia:
      break
    case .copyLink(let url):
      ReadingClipboard.copy(url.absoluteString)
    case .shareAsImage(let exportTranslation):
      exportPostImage?(post, translation: exportTranslation)
    case .openInNewWindow(let id, let owner):
      actions.postWindowOpener?.open(id, owner)
    case .reply(let id, let context):
      compose?.open(.reply(id), context)
    case .quote(let id, let context):
      compose?.open(.quote(id), context)
    case .saveMedia(let ids, let choice):
      guard let mediaSaver, mediaOperations?.owner == post.owner else { return }
      let batch =
        mediaOperations?.batch(
          owner: post.owner, post: post.id, media: post.media, appearance: post.appearance)
        ?? MediaSaveBatch(
          owner: post.owner, media: post.media, post: post.id, appearance: post.appearance)
      for id in ids { batch.select(choice ?? .best, for: id) }
      batch.save(ids, using: mediaSaver)
      let presentation = MediaSavePresentation(owner: post.owner, media: post.media, batch: batch)
      if let mediaSaveFeedback {
        mediaSaveFeedback.show(presentation)
      } else {
        menuState.quickSave = presentation
      }
    case .conversationMute(let muted, let retryUnknown):
      guard let nativeActions else { return }
      Task { await nativeActions.changeMute(muted, post: post, retryUnknown: retryUnknown) }
    case .postAnalytics:
      menuState.showsAnalytics = true
    case .viewInteractionDirectory(let id, let directory):
      openRoute?.open(.postInteractions(id, directory))
    case .editHistory(let latest):
      openRoute?.open(.editHistory(latest))
    case .reportOnX(let id):
      postReportPresentation?.open(PostManagementTarget(owner: post.owner, post: id))
    case .postManagement(let id, let isRoot):
      postManagementPresentation?.open(
        PostManagementRequest(
          target: PostManagementTarget(owner: post.owner, post: id), isRoot: isRoot))
    case .hiddenReplies(let id):
      openRoute?.open(.hiddenReplies(id))
    case .manageReply(let root, let reply):
      hiddenReplyPresentation?.open(HiddenReplyTarget(owner: post.owner, root: root, reply: reply))
    case .copyText(let text):
      ReadingClipboard.copy(text)
    case .copyTranslation(let translated):
      ReadingClipboard.copy(translated)
    case .retranslate:
      translation.retranslate(
        PostTranslationSnapshot.askedInput(
          post: post, expanded: expanded, previewOnly: previewOnly,
          focalTranslation: focalTranslation, preferences: services.preferences,
          translationSettings: services.translationSettings, translation: translation))
    case .postVideo(let source, let context):
      compose?.openWithVideo?(source, context)
    case .openInBrowser(let url):
      #if canImport(UIKit)
        browser?.open(url)
      #else
        _ = url
      #endif
    case .feedback(let position, let key):
      guard let model = recommendationFeedback?.model else { return }
      Task { await model.perform(position, key: key) }
    case .deletePost:
      menuState.confirmingDelete = true
    }
  }
}
