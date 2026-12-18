import Foundation
import Observation
import RoostDomain
import RoostIdentity

/// Centralizes per-scene modal sheet state so `isUncovered` is derived from one owner
/// instead of a 15-field manual conjunction scattered across `ReadingShell`.
@MainActor @Observable final class ShellRouter {
  var managingAccounts = false
  #if canImport(UIKit)
    var composing: ComposerPresentation?
    var composingThread: ThreadComposerPresentation?
  #endif
  var postedCommunity: (id: String, owner: AccountRef)?
  var publicationReview: (owner: AccountRef, tab: AppTab)?
  /// When a confirmed post last asked the account's own profile to read again; reviewing the
  /// profile afterwards reuses that read instead of cancelling it.
  var ownProfileReadAfter: ContinuousClock.Instant?
  /// A new post continued as a thread opens it once the post editor has gone.
  var continuingThread: ThreadDraft?
  var exportingPost: PostImageExportRequest?
  var replyPermissionsTarget: PostManagementRequest?
  var hiddenReplyTarget: HiddenReplyTarget?
  var reportingPost: PostManagementTarget?
  var listMembershipUser: ListMembershipRequest?
  var browsingDrafts: DraftListModel?
  var mediaSaveDetails: MediaSavePresentation?
  var managingTimelines = false
  /// A custom source chosen in Timelines, opened once that sheet has gone so its push is seen.
  var openingCustomSource: CustomTimelineSource?
  /// A post opened from Drafts (one just published), pushed once Drafts has gone.
  var openingFromDrafts: (route: AppRoute, tab: AppTab)?
  /// Why switching accounts from the drawer failed, shown until dismissed.
  var accountSwitchFailure: String?
  /// Shares the extension left that were not turned into drafts; shown once nothing else is.
  var shareNotice: ShareImportReport?
  var waitingShareNotice: ShareImportReport?
  /// Shares that wait for a later try are mentioned once per account session.
  var mentionedWaitingShares = false

  var hasModalPresentation: Bool {
    #if canImport(UIKit)
      if composing != nil || composingThread != nil { return true }
    #endif
    return managingAccounts
      || exportingPost != nil
      || replyPermissionsTarget != nil
      || hiddenReplyTarget != nil
      || reportingPost != nil
      || listMembershipUser != nil
      || shareNotice != nil
      || browsingDrafts != nil
      || mediaSaveDetails != nil
      || managingTimelines
      || accountSwitchFailure != nil
  }

  func isUncovered(
    actionConfirmationPending: Bool,
    challengePending: Bool,
    browserActive: Bool
  ) -> Bool {
    !actionConfirmationPending && !challengePending && !browserActive
      && !hasModalPresentation
  }
}
