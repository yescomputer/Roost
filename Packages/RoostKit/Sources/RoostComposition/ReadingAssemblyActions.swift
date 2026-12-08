import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostShare
import RoostUI

@MainActor final class SharedActionResources {
  let interactions: PostInteractionsModel
  let pollVoting: PollVotingModel
  let deletionCoordinator: PostDeletionCoordinator
  let history: ReadingHistoryStore
  let follows: FollowModel
  let userActions: UserActionModel
  let managementUpdates: PostManagementUpdates
  let reportPosts: (any PostReportPreparing)?
  let profileEditor: (any OwnProfileEditing)?
  let profileDetails: (any ProfileDetailsReading)?
  let replyPermissionsManager: (any ReplyPermissionManaging)?
  let contentDisclosureManager: (any ContentDisclosureManaging)?
  let profilePostPinManager: (any ProfilePostPinManaging)?
  let hiddenReplyManager: (any HiddenReplyManaging)?
  let conversationMuting: (any ConversationMuting)?
  let analytics: (any PostAnalyticsReading)?
  let timelineFeedbackSource: (any TimelineFeedbackServing)?
  let profileRelationsSource: (any ProfileRelationshipChanging)?
  let reader: TimelineReader
  let store: TimelineStore

  init(
    interactions: PostInteractionsModel,
    pollVoting: PollVotingModel,
    deletionCoordinator: PostDeletionCoordinator,
    history: ReadingHistoryStore,
    follows: FollowModel,
    userActions: UserActionModel,
    managementUpdates: PostManagementUpdates,
    reportPosts: (any PostReportPreparing)?,
    profileEditor: (any OwnProfileEditing)?,
    profileDetails: (any ProfileDetailsReading)?,
    replyPermissionsManager: (any ReplyPermissionManaging)?,
    contentDisclosureManager: (any ContentDisclosureManaging)?,
    profilePostPinManager: (any ProfilePostPinManaging)?,
    hiddenReplyManager: (any HiddenReplyManaging)?,
    conversationMuting: (any ConversationMuting)?,
    analytics: (any PostAnalyticsReading)?,
    timelineFeedbackSource: (any TimelineFeedbackServing)?,
    profileRelationsSource: (any ProfileRelationshipChanging)?,
    reader: TimelineReader,
    store: TimelineStore
  ) {
    self.interactions = interactions
    self.pollVoting = pollVoting
    self.deletionCoordinator = deletionCoordinator
    self.history = history
    self.follows = follows
    self.userActions = userActions
    self.managementUpdates = managementUpdates
    self.reportPosts = reportPosts
    self.profileEditor = profileEditor
    self.profileDetails = profileDetails
    self.replyPermissionsManager = replyPermissionsManager
    self.contentDisclosureManager = contentDisclosureManager
    self.profilePostPinManager = profilePostPinManager
    self.hiddenReplyManager = hiddenReplyManager
    self.conversationMuting = conversationMuting
    self.analytics = analytics
    self.timelineFeedbackSource = timelineFeedbackSource
    self.profileRelationsSource = profileRelationsSource
    self.reader = reader
    self.store = store
  }

  func makeServices(owner: AccountRef?) -> PostActionServices {
    PostActionServices(
      interactions: interactions, pollVoting: pollVoting,
      deletion: PostDeletionModel(
        coordinator: deletionCoordinator, history: history, updates: managementUpdates,
        owner: owner),
      follows: follows, userActions: userActions,
      replyPermissions: ReplyPermissionsModel(
        manager: replyPermissionsManager, reader: reader, updates: managementUpdates,
        owner: owner),
      contentDisclosures: PostDisclosureModel(
        manager: contentDisclosureManager, reader: reader, updates: managementUpdates,
        owner: owner),
      profilePostPins: ProfilePostPinModel(
        manager: profilePostPinManager, reader: reader, updates: managementUpdates,
        owner: owner),
      hiddenReplies: HiddenReplyModel(
        manager: hiddenReplyManager, reader: reader, updates: managementUpdates,
        owner: owner),
      updates: managementUpdates, reportPosts: reportPosts,
      profileEditor: profileEditor,
      native: PostActionsModel(muting: conversationMuting, analytics: analytics, owner: owner),
      feedback: TimelineFeedbackModel(source: timelineFeedbackSource, owner: owner),
      profileRelations: ProfileRelationsModel(
        source: profileRelationsSource, store: store, owner: owner),
      profileFollowingContexts: ProfileFollowingContexts(source: profileDetails, owner: owner),
      profileDetails: profileDetails)
  }
}

extension ReadingAssemblyCore {
  func makeSharedActions(reading: SharedReadingResources) -> SharedActionResources {
    let adapters = backend.makeActionAdapters(context: backendContext, reader: reading.reader)
    let interactionReader = reading.reader
    let interactions = PostInteractionsModel(
      coordinator: PostInteractionCoordinator(
        store: store, performer: adapters.mutations, persistence: cache),
      read: { try await interactionReader.postInteractionState($0) })
    let pollVoting = PollVotingModel(
      coordinator: availability.canVote
        ? PollVoteCoordinator(
          performer: adapters.pollVotes, journal: pollVoteJournal, store: store) : nil)
    let notifyRelationshipChanged: @MainActor (FollowTarget) -> Void = { [weak self] target in
      self?.relationshipChanged?(target)
    }
    let userActions = UserActionModel(
      performer: availability.canChangeUser ? adapters.userActions : nil,
      changed: notifyRelationshipChanged)
    let follows = FollowModel(
      coordinator: FollowCoordinator(store: store, performer: adapters.following),
      changed: notifyRelationshipChanged)
    let managementUpdates = PostManagementUpdates()
    let deletionCoordinator = PostDeletionCoordinator(
      store: store,
      performer: DeferredPostDeletion(make: adapters.deletionFactory), persistence: cache)

    return SharedActionResources(
      interactions: interactions, pollVoting: pollVoting,
      deletionCoordinator: deletionCoordinator, history: history,
      follows: follows, userActions: userActions,
      managementUpdates: managementUpdates, reportPosts: adapters.reportPosts,
      profileEditor: adapters.profileEditor, profileDetails: adapters.profileDetails,
      replyPermissionsManager: adapters.replyPermissions,
      contentDisclosureManager: adapters.contentDisclosures,
      profilePostPinManager: adapters.profilePostPins,
      hiddenReplyManager: adapters.hiddenReplies,
      conversationMuting: adapters.conversationMuting, analytics: adapters.analytics,
      timelineFeedbackSource: adapters.timelineFeedback,
      profileRelationsSource: adapters.profileRelationships,
      reader: reading.reader, store: store)
  }
}
