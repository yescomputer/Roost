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

@MainActor final class SharedCollectionResources {
  let pinChanges: (any PinnedTimelinesChanging)?
  let listFollowing: (any ListFollowChanging)?
  let membership: (any CommunityMembershipChanging)?
  let listManager: (any ListManaging)?
  let listMuting: (any ListMuting)?
  let listBanners: (any ListBannerChanging)?
  let listBannerFiles: ListBannerFileJournal
  let listBannerCleanupFailed: @MainActor () -> Bool
  let customTimelineSources: CustomTimelineSourceStore
  let customTimelinePreviewer: (any CustomTimelinePreviewing)?
  let syntheticSnifferCandidates:
    (@Sendable (WebTimelineSnifferPreset) -> [SniffedTimelineCandidate])?
  let reader: TimelineReader

  init(
    pinChanges: (any PinnedTimelinesChanging)?,
    listFollowing: (any ListFollowChanging)?,
    membership: (any CommunityMembershipChanging)?,
    listManager: (any ListManaging)?,
    listMuting: (any ListMuting)?,
    listBanners: (any ListBannerChanging)?,
    listBannerFiles: ListBannerFileJournal,
    listBannerCleanupFailed: @escaping @MainActor () -> Bool,
    customTimelineSources: CustomTimelineSourceStore,
    customTimelinePreviewer: (any CustomTimelinePreviewing)?,
    syntheticSnifferCandidates: (
      @Sendable (WebTimelineSnifferPreset) -> [SniffedTimelineCandidate]
    )?,
    reader: TimelineReader
  ) {
    self.pinChanges = pinChanges
    self.listFollowing = listFollowing
    self.membership = membership
    self.listManager = listManager
    self.listMuting = listMuting
    self.listBanners = listBanners
    self.listBannerFiles = listBannerFiles
    self.listBannerCleanupFailed = listBannerCleanupFailed
    self.customTimelineSources = customTimelineSources
    self.customTimelinePreviewer = customTimelinePreviewer
    self.syntheticSnifferCandidates = syntheticSnifferCandidates
    self.reader = reader
  }

  func makeServices(owner: AccountRef?) -> CollectionServices {
    CollectionServices(
      pinning: PinningModel(changer: pinChanges, owner: owner),
      listFollows: ListFollowModel(changer: listFollowing, owner: owner),
      listAppearance: ListAppearanceModel(
        muting: listMuting, banners: listBanners,
        files: listBannerFiles, fileCleanupFailed: listBannerCleanupFailed(), owner: owner),
      listManagement: ListManagementModel(manager: listManager, reader: reader, owner: owner),
      memberships: CommunityMembershipModel(changer: membership, owner: owner),
      customTimelines: CustomTimelinesModel(
        store: customTimelineSources, previewer: customTimelinePreviewer,
        syntheticCandidates: syntheticSnifferCandidates, owner: owner))
  }
}

extension ReadingAssemblyCore {
  func makeSharedCollections(reading: SharedReadingResources) -> SharedCollectionResources {
    let adapters = backend.makeCollectionAdapters(context: backendContext)
    return SharedCollectionResources(
      pinChanges: adapters.pinning,
      listFollowing: adapters.listFollowing,
      membership: adapters.membership,
      listManager: adapters.lists,
      listMuting: adapters.listMuting,
      listBanners: adapters.listBanners,
      listBannerFiles: listBannerFiles,
      listBannerCleanupFailed: { [weak self] in self?.listBannerCleanupFailed ?? false },
      customTimelineSources: customTimelineSources,
      customTimelinePreviewer: adapters.customTimelinePreviewer,
      syntheticSnifferCandidates: adapters.syntheticSnifferCandidates,
      reader: reading.reader)
  }
}
