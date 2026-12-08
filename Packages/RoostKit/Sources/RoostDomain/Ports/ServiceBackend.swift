/// Pure backend modes. Hybrid synthetic+live mode is intentionally absent (Q5=B).
public nonisolated enum BackendMode: Sendable, Equatable {
  case live
  case local
  #if DEBUG
    case synthetic
    public var isSynthetic: Bool { self == .synthetic }
  #else
    public var isSynthetic: Bool { false }
  #endif

  public var isLive: Bool { self == .live }
}

/// Single capability snapshot derived from the active backend and reviewed contract registry.
/// Live adapters still enforce their exact contracts, ownership, material, and account rights.
public nonisolated struct ServiceCapabilities: Sendable, Equatable {
  public let mode: BackendMode
  public let canPublish: Bool
  public let canReadEditHistory: Bool
  public let canReadPostQuotes: Bool
  public let canReadPostReposts: Bool
  public let canReadOwnPostLikes: Bool
  public let canReadOwnLikes: Bool
  public let canReadProfileArticles: Bool
  public let canReadProfileReposts: Bool
  public let canVote: Bool
  public let canPinTimelines: Bool
  public let canFollowLists: Bool
  public let canJoinCommunities: Bool
  public let managesLists: Bool
  public let canChangeUser: Bool
  public let canEditProfile: Bool
  public let profileAvatar: Bool
  public let profileBanner: Bool
  public let profileBannerRemoval: Bool
  public let replyPermissions: Bool
  public let contentDisclosures: Bool
  public let profilePostPins: Bool
  public let hiddenReplies: Bool
  public let canReportPosts: Bool
  public let canUseChat: Bool
  public let canListenSpaces: Bool
  public let mediaPolicy: PostMediaPolicy
  public let threadMediaPolicy: PostMediaPolicy
  public let uploads: PostUploadAvailability

  public init(
    mode: BackendMode,
    canPublish: Bool = false,
    canReadEditHistory: Bool = false,
    canReadPostQuotes: Bool = false,
    canReadPostReposts: Bool = false,
    canReadOwnPostLikes: Bool = false,
    canReadOwnLikes: Bool = false,
    canReadProfileArticles: Bool = false,
    canReadProfileReposts: Bool = false,
    canVote: Bool = false,
    canPinTimelines: Bool = false,
    canFollowLists: Bool = false,
    canJoinCommunities: Bool = false,
    managesLists: Bool = false,
    canChangeUser: Bool = false,
    canEditProfile: Bool = false,
    profileAvatar: Bool = false,
    profileBanner: Bool = false,
    profileBannerRemoval: Bool = false,
    replyPermissions: Bool = false,
    contentDisclosures: Bool = false,
    profilePostPins: Bool = false,
    hiddenReplies: Bool = false,
    canReportPosts: Bool = false,
    canUseChat: Bool = false,
    canListenSpaces: Bool = false,
    mediaPolicy: PostMediaPolicy = PostMediaPolicy(
      newPostMaximum: 0, replyMaximum: 0, quoteMaximum: 0, communityMaximum: 0),
    threadMediaPolicy: PostMediaPolicy = PostMediaPolicy(
      newPostMaximum: 0, replyMaximum: 0, quoteMaximum: 0),
    uploads: PostUploadAvailability = PostUploadAvailability(gif: false, video: false)
  ) {
    self.mode = mode
    self.canPublish = canPublish
    self.canReadEditHistory = canReadEditHistory
    self.canReadPostQuotes = canReadPostQuotes
    self.canReadPostReposts = canReadPostReposts
    self.canReadOwnPostLikes = canReadOwnPostLikes
    self.canReadOwnLikes = canReadOwnLikes
    self.canReadProfileArticles = canReadProfileArticles
    self.canReadProfileReposts = canReadProfileReposts
    self.canVote = canVote
    self.canPinTimelines = canPinTimelines
    self.canFollowLists = canFollowLists
    self.canJoinCommunities = canJoinCommunities
    self.managesLists = managesLists
    self.canChangeUser = canChangeUser
    self.canEditProfile = canEditProfile
    self.profileAvatar = profileAvatar
    self.profileBanner = profileBanner
    self.profileBannerRemoval = profileBannerRemoval
    self.replyPermissions = replyPermissions
    self.contentDisclosures = contentDisclosures
    self.profilePostPins = profilePostPins
    self.hiddenReplies = hiddenReplies
    self.canReportPosts = canReportPosts
    self.canUseChat = canUseChat
    self.canListenSpaces = canListenSpaces
    self.mediaPolicy = mediaPolicy
    self.threadMediaPolicy = threadMediaPolicy
    self.uploads = uploads
  }

  public static var local: Self { Self(mode: .local) }
  #if DEBUG
    public static var synthetic: Self {
      Self(
        mode: .synthetic,
        canPublish: true,
        canReadEditHistory: true,
        canReadPostQuotes: true,
        canReadPostReposts: true,
        canReadOwnPostLikes: true,
        canReadOwnLikes: true,
        canReadProfileArticles: true,
        canReadProfileReposts: true,
        canVote: true,
        canPinTimelines: true,
        canFollowLists: true,
        canJoinCommunities: true,
        managesLists: true,
        canChangeUser: true,
        canEditProfile: true,
        profileAvatar: true,
        profileBanner: true,
        profileBannerRemoval: true,
        replyPermissions: false,
        contentDisclosures: false,
        profilePostPins: false,
        hiddenReplies: false,
        canReportPosts: false,
        canUseChat: true,
        canListenSpaces: true,
        mediaPolicy: PostMediaPolicy(
          newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 4, communityMaximum: 4),
        threadMediaPolicy: PostMediaPolicy(newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 0),
        uploads: PostUploadAvailability(gif: true, video: true))
    }
  #endif
}
