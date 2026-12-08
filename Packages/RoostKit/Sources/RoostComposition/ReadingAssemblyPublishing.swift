import Foundation
import RoostAppleBridges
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

extension ReadingAssemblyCore {
  func makePublishing() -> PublishingServices {
    let quoteAddress: LivePostPublisher.QuoteAddress = { [store] post, owner in
      CanonicalLink.post(post, username: await store.authorUsername(of: post, account: owner.id))
    }
    let adapters = backend.makePublishingAdapters(
      context: backendContext, quoteAddress: quoteAddress)
    #if canImport(UIKit)
      let uploadTasks: MediaTaskCenter? = MediaTaskCenter(host: ApplicationBackgroundHost())
    #else
      let uploadTasks: MediaTaskCenter? = nil
    #endif
    let threadMediaPolicy = availability.threadMediaPolicy
    let publishing = PublishCoordinator(
      drafts: draftStore, attachments: attachmentStore,
      uploader: MediaUploader(
        commands: adapters.uploads, policy: uploadWait,
        scratch: FileManager.default.temporaryDirectory.appendingPathComponent(
          "Roost-uploads", isDirectory: true),
        manifests: UploadManifestStore(persistence: persistence), recovery: .confirmedResultsOnly),
      publisher: adapters.publishing, category: availability.uploads.category,
      metadata: adapters.photoMetadata,
      mediaTasks: uploadTasks,
      animatedUploader: MediaUploader(
        commands: adapters.gifUploads, policy: uploadWait,
        scratch: FileManager.default.temporaryDirectory.appendingPathComponent("Roost-gif-uploads"),
        manifests: UploadManifestStore(persistence: persistence),
        recovery: .confirmedResultsWithPolling),
      videoUploader: MediaUploader(
        commands: adapters.videoUploads, policy: uploadWait,
        scratch: FileManager.default.temporaryDirectory.appendingPathComponent(
          "Roost-video-uploads"),
        manifests: UploadManifestStore(persistence: persistence),
        recovery: .confirmedResultsWithPolling),
      choiceImageUploader: MediaUploader(
        commands: adapters.choiceImageUploads, policy: uploadWait,
        scratch: FileManager.default.temporaryDirectory.appendingPathComponent(
          "Roost-choice-images"),
        manifests: UploadManifestStore(persistence: persistence), recovery: .confirmedResultsOnly),
      pollCards: adapters.pollCards, threadDrafts: threadDraftStore,
      sourceGifs: adapters.sourceGifs,
      mediaPolicy: availability.mediaPolicy,
      threadMediaPolicy: threadMediaPolicy,
      onConfirmed: { [communityUpdates] draft, owner, _ in
        if let destination = draft.target.communityDestination {
          await communityUpdates.confirm(destination.id, owner: owner)
        }
      })
    let threadPublishing = ThreadPublishCoordinator(
      threads: threadDraftStore, drafts: draftStore, publishing: publishing,
      verifier: adapters.threadVerifier,
      mediaPolicy: threadMediaPolicy)

    let journal = UnsentPublicationStore(persistence: persistence)
    #if DEBUG
      let coordinatorJournal = adapters.unsentJournal?(journal) ?? journal
    #else
      let coordinatorJournal = journal
    #endif
    let unsent = adapters.unsent.map {
      UnsentCoordinator(
        service: $0, drafts: draftStore, journal: coordinatorJournal,
        attachments: attachmentStore, publisher: publishing, verifier: adapters.threadVerifier)
    }
    constructed(.publishing)
    return PublishingServices(
      coordinator: publishing, threads: threadPublishing, community: adapters.publishing,
      unsent: unsent, drafts: draftStore, unsentJournal: journal, quoteAddress: quoteAddress)
  }
}
