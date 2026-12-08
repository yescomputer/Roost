public import RoostContracts
public import RoostDomain

extension PostUploadAvailability {
  public static let reviewed: PostUploadAvailability = {
    let registry = EndpointRegistry.bundled
    return PostUploadAvailability(
      gif: registry.reviewed(.xMedia01Web2) != nil && registry.reviewed(.xMedia01Web3) != nil,
      video: registry.reviewed(.xMedia01Web6) != nil && registry.reviewed(.xMedia01Web3) != nil)
  }()
}

extension ServiceCapabilities {
  public init(mode: BackendMode, reviewed: [ReviewedEndpoint] = EndpointRegistry.bundled.reviewed) {
    let records = Set(reviewed.map(\.id))
    func enabled(_ ids: [EndpointID]) -> Bool { ids.allSatisfy { records.contains($0.rawValue) } }
    let live = mode.isLive
    let synthetic = mode.isSynthetic
    func feature(_ ids: [EndpointID], syntheticSupport: Bool = true) -> Bool {
      (synthetic && syntheticSupport) || (live && enabled(ids))
    }
    func planned(_ ids: [PlannedEndpointID]) -> Bool {
      synthetic || (live && ids.allSatisfy { records.contains($0.rawValue) })
    }
    let threadMixed = synthetic || (live && enabled([.xgql317Web9, .xgql317Web10]))
    self.init(
      mode: mode,
      canPublish: feature([.xgql317Web12]),
      canReadEditHistory: feature([.rweb043Web1]),
      canReadPostQuotes: feature([.xgql398Web2]),
      canReadPostReposts: feature([.rweb044Web1]),
      canReadOwnPostLikes: feature([.rweb045Web1]),
      canReadOwnLikes: feature([.rweb040Web1]),
      canReadProfileArticles: feature([.rweb041Web1]),
      canReadProfileReposts: feature([.rweb075Web1]),
      canVote: feature([.xCard01Web1]),
      canPinTimelines: feature([.xgql378Web1, .xgql154Web1]),
      canFollowLists: feature([.rweb013Web1, .rweb014Web1]),
      canJoinCommunities: feature([.rweb016Web1, .rweb017Web1]),
      managesLists: feature([
        .rweb027Web1, .rweb028Web1, .rweb029Web1, .rweb030Web1,
        .rweb031Web1, .rweb032Web1, .rweb012Web1,
      ]),
      canChangeUser: feature([
        .xRest05Web1, .xRest06Web1, .xRest07Web1, .xRest08Web1,
      ]),
      canEditProfile: feature([.xRest02Web1, .xgql439Web2]),
      profileAvatar: feature([.xMedia01Web8, .xRest03Web1]),
      profileBanner: feature([.xMedia01Web9, .xRest04Web1]),
      profileBannerRemoval: feature([.rweb042Web1]),
      replyPermissions: feature(
        [.rweb033Web1, .rweb034Web2, .rweb035Web1, .xgql440Web1], syntheticSupport: false),
      contentDisclosures: feature(
        [.xgql118Web1, .xgql119Web1, .xgql440Web1], syntheticSupport: false),
      profilePostPins: feature(
        [.xgql379Web1, .xgql153Web1, .xgql438Web1, .xgql440Web1], syntheticSupport: false),
      hiddenReplies: feature(
        [.rweb038Web1, .rweb039Web1, .xgql373Web1, .xgql440Web1], syntheticSupport: false),
      canReportPosts: live && enabled([.xgql440Web1]),
      canUseChat: planned([.xgql175Web1, .xgql215Web1, .xgql372Web1]),
      canListenSpaces: synthetic,
      mediaPolicy: PostMediaPolicy(
        newPostMaximum: synthetic || (live && enabled([.xgql317Web6]))
          ? 4 : (live && enabled([.xgql317Web4]) ? 2 : 0),
        replyMaximum: synthetic || (live && enabled([.xgql317Web8])) ? 4 : 0,
        quoteMaximum: synthetic || (live && enabled([.xgql317Web7])) ? 4 : 0,
        communityMaximum: planned([.xgql317Web11]) ? 4 : 0),
      threadMediaPolicy: PostMediaPolicy(
        newPostMaximum: threadMixed ? 4 : 0, replyMaximum: threadMixed ? 4 : 0, quoteMaximum: 0),
      uploads: PostUploadAvailability(
        gif: synthetic || enabled([.xMedia01Web2, .xMedia01Web3]),
        video: synthetic || enabled([.xMedia01Web6, .xMedia01Web3])))
  }

  public static var live: Self { Self(mode: .live) }
}
