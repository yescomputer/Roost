import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity
import RoostLinks

private nonisolated struct PreparedAccountViews: Sendable {
  let account: AccountRef
  let allRaw: String
  let all: NotificationViews
  let mentionsRaw: String
  let mentions: NotificationViews

  init(account: AccountRef, snapshot: PreferenceSnapshot) {
    self.account = account
    let empty = NotificationViews([])!
    let allRaw = snapshot.value(.notificationViews)
    self.allRaw = allRaw
    all = allRaw == empty.storedValue ? empty : (NotificationViews(storedValue: allRaw) ?? empty)
    let mentionsRaw = snapshot.value(.notificationMentionViews)
    self.mentionsRaw = mentionsRaw
    mentions =
      mentionsRaw == empty.storedValue
      ? empty : (NotificationViews(storedValue: mentionsRaw) ?? empty)
  }
}

private nonisolated struct AccountLoadResult: Sendable {
  let snapshot: PreferenceSnapshot
  let preparedViews: PreparedAccountViews
}

/// Each interested model holds one reference until its selection changes or the load
/// finishes. The observers capture just the task so the last owner cancels the read.
private nonisolated final class AccountLoadFlight: Sendable {
  let account: AccountRef
  let task: Task<AccountLoadResult, any Error>

  init(account: AccountRef, store: any PreferenceStoring) {
    self.account = account
    task = Task {
      try Task.checkCancellation()
      await store.synchronize(account)
      try Task.checkCancellation()
      let snapshot = try await store.read(.account(account.id), owner: account)
      try Task.checkCancellation()
      let preparedViews = PreparedAccountViews(account: account, snapshot: snapshot)
      return AccountLoadResult(snapshot: snapshot, preparedViews: preparedViews)
    }
  }
  deinit { task.cancel() }
}

public enum PreferencesLoadState: Sendable, Equatable { case idle, loading, ready, failed }
@MainActor @Observable
public final class PreferencesModel {
  private var ownAppearance: AppAppearance = .system
  private var ownTextSize: ReadingTextSize = .standard
  private var ownImageQuality: SavedImageQuality = .auto
  public private(set) var replySort: ReplySort = .relevance
  public private(set) var homeSort: HomeTimelineSort = .ranked
  public private(set) var followingOrder: FollowingTimelineOrder = .latest
  public private(set) var searchFilter: SearchResultFilter = .top
  public private(set) var communitySort: CommunityTimelineSort = .latest
  public private(set) var hideRecommendedFollows = true
  public private(set) var deduplicateHome = false
  private var ownAutomaticRefresh = true
  private var ownFollowingPosition = RefreshPosition.keepPosition
  private var ownOtherPosition = RefreshPosition.showNewest
  private var ownHomeReselection: HomeReselection = .topThenRefresh
  private var ownHomeChrome: HomeChrome = .titleAndTabs
  private var ownMediaAutoplay: MediaAutoplay = .wifi
  private var ownVideoQuality: VideoQuality = .auto
  private var ownCloseVideoAtEnd = false
  private var ownLandscapeVideoFullscreen = false
  private var ownStripLinkTracking = true
  private(set) var disclosureFilters = DisclosureFilters()
  private(set) var saveSearchHistory = false
  private var ownInAppBrowser = false
  private var ownShowShare = false
  private var ownShowViews = true
  public private(set) var hideForYou = false
  private var ownHideHomeComposer = false
  private var ownPreviewTranslation = true
  private var ownAutomaticTranslation = true
  private var ownTranslationDisplayMode: TranslationDisplayMode = .translation
  private var ownTranslationTargetLanguage: String = TranslationTargetLanguage.appLocaleCode
  private var ownTranslationSkipLanguages = TranslationSkipLanguages()
  private var ownAutoTranslateArticles = true
  private var ownTranslateAhead = true
  private var ownAutoTranslateTimelinePosts = true
  private var ownAutoTranslateReplies = false
  private var ownAutoTranslateQuotes = true
  private var ownConfirmLike = false
  private var ownConfirmFollow = false
  private var ownConfirmPost = false
  private var ownCountDisplay: CountDisplay = .compact
  private var ownPostSendDelay: PostSendDelay = .off
  private var ownReadingDensity: ReadingDensity = .comfortable
  private var ownLineHeight: ReadingLineHeight = .standard
  private var ownAccentColor: AccentChoice = .system
  private var ownMediaSize: MediaSize = .standard
  private var ownCollapseLongPosts = true
  private var ownPostLineLimit = PostLineLimit.defaultValue
  private var ownTabBarConfiguration = TabBarConfiguration.defaultValue
  private var ownTimelineActionArrangement = TimelineActionArrangement.defaultValue
  private var ownShowAuthorHandle = true
  private var ownShowVerificationBadge = true
  /// Taps and write results may play a haptic; never before X confirms a result.
  private var ownHaptics = true
  private var ownCheckUpdatesOnLaunch = false
  private var ownShowSensitiveMedia = true

  public var appearance: AppAppearance { deviceOwner?.appearance ?? ownAppearance }
  public var textSize: ReadingTextSize { deviceOwner?.textSize ?? ownTextSize }
  public var imageQuality: SavedImageQuality { deviceOwner?.imageQuality ?? ownImageQuality }
  public var automaticRefresh: Bool { deviceOwner?.automaticRefresh ?? ownAutomaticRefresh }
  var followingPosition: RefreshPosition {
    deviceOwner?.followingPosition ?? ownFollowingPosition
  }
  var otherPosition: RefreshPosition { deviceOwner?.otherPosition ?? ownOtherPosition }
  public var homeReselection: HomeReselection { deviceOwner?.homeReselection ?? ownHomeReselection }
  public var homeChrome: HomeChrome { deviceOwner?.homeChrome ?? ownHomeChrome }
  public var mediaAutoplay: MediaAutoplay { deviceOwner?.mediaAutoplay ?? ownMediaAutoplay }
  public var videoQuality: VideoQuality { deviceOwner?.videoQuality ?? ownVideoQuality }
  public var closeVideoAtEnd: Bool { deviceOwner?.closeVideoAtEnd ?? ownCloseVideoAtEnd }
  public var landscapeVideoFullscreen: Bool {
    deviceOwner?.landscapeVideoFullscreen ?? ownLandscapeVideoFullscreen
  }
  var stripLinkTracking: Bool { deviceOwner?.stripLinkTracking ?? ownStripLinkTracking }
  func outgoingLink(_ url: URL) -> URL {
    stripLinkTracking ? SafeTextURL.removingTracking(from: url) : url
  }
  public var inAppBrowser: Bool { deviceOwner?.inAppBrowser ?? ownInAppBrowser }
  public var showShare: Bool { deviceOwner?.showShare ?? ownShowShare }
  public var showViews: Bool { deviceOwner?.showViews ?? ownShowViews }
  public var hideHomeComposer: Bool { deviceOwner?.hideHomeComposer ?? ownHideHomeComposer }
  public var previewTranslation: Bool { deviceOwner?.previewTranslation ?? ownPreviewTranslation }
  public var automaticTranslation: Bool {
    deviceOwner?.automaticTranslation ?? ownAutomaticTranslation
  }
  public var translationDisplayMode: TranslationDisplayMode {
    deviceOwner?.translationDisplayMode ?? ownTranslationDisplayMode
  }
  public var translationTargetLanguage: String {
    deviceOwner?.translationTargetLanguage ?? ownTranslationTargetLanguage
  }
  public var translationSkipLanguages: TranslationSkipLanguages {
    deviceOwner?.translationSkipLanguages ?? ownTranslationSkipLanguages
  }
  public var autoTranslateArticles: Bool {
    deviceOwner?.autoTranslateArticles ?? ownAutoTranslateArticles
  }
  public var translateAhead: Bool { deviceOwner?.translateAhead ?? ownTranslateAhead }
  public var autoTranslateTimelinePosts: Bool {
    deviceOwner?.autoTranslateTimelinePosts ?? ownAutoTranslateTimelinePosts
  }
  public var autoTranslateReplies: Bool {
    deviceOwner?.autoTranslateReplies ?? ownAutoTranslateReplies
  }
  public var autoTranslateQuotes: Bool {
    deviceOwner?.autoTranslateQuotes ?? ownAutoTranslateQuotes
  }
  public var confirmLike: Bool { deviceOwner?.confirmLike ?? ownConfirmLike }
  public var confirmFollow: Bool { deviceOwner?.confirmFollow ?? ownConfirmFollow }
  public var confirmPost: Bool { deviceOwner?.confirmPost ?? ownConfirmPost }
  public var countDisplay: CountDisplay { deviceOwner?.countDisplay ?? ownCountDisplay }
  public var postSendDelay: PostSendDelay { deviceOwner?.postSendDelay ?? ownPostSendDelay }
  public var readingDensity: ReadingDensity { deviceOwner?.readingDensity ?? ownReadingDensity }
  public var lineHeight: ReadingLineHeight { deviceOwner?.lineHeight ?? ownLineHeight }
  public var accentColor: AccentChoice { deviceOwner?.accentColor ?? ownAccentColor }
  public var mediaSize: MediaSize { deviceOwner?.mediaSize ?? ownMediaSize }
  public var collapseLongPosts: Bool { deviceOwner?.collapseLongPosts ?? ownCollapseLongPosts }
  public var postLineLimit: Int { deviceOwner?.postLineLimit ?? ownPostLineLimit }
  public var tabBarConfiguration: TabBarConfiguration {
    deviceOwner?.tabBarConfiguration ?? ownTabBarConfiguration
  }
  public var timelineActionArrangement: TimelineActionArrangement {
    deviceOwner?.timelineActionArrangement ?? ownTimelineActionArrangement
  }
  public var showAuthorHandle: Bool { deviceOwner?.showAuthorHandle ?? ownShowAuthorHandle }
  public var showVerificationBadge: Bool {
    deviceOwner?.showVerificationBadge ?? ownShowVerificationBadge
  }
  public var haptics: Bool { deviceOwner?.haptics ?? ownHaptics }
  public var showSensitiveMedia: Bool { deviceOwner?.showSensitiveMedia ?? ownShowSensitiveMedia }
  public var checkUpdatesOnLaunch: Bool {
    deviceOwner?.checkUpdatesOnLaunch ?? ownCheckUpdatesOnLaunch
  }
  public var effectiveTimelineActionArrangement: TimelineActionArrangement {
    guard timelineActionArrangement.isDefault else { return timelineActionArrangement }
    var result = timelineActionArrangement
    if let updated = result.setting(.views, visible: showViews) { result = updated }
    if let updated = result.setting(.share, visible: showShare) { result = updated }
    return result
  }
  /// Only confirmed preferences may form a Home query. Nil means they cannot be read safely;
  /// an empty collection means the account has explicitly saved, or defaults to, no exclusions.
  public private(set) var topicExclusions: TopicExclusions?
  public private(set) var notificationViews = NotificationViews([])!
  public private(set) var notificationMentionViews = NotificationViews([])!
  public private(set) var timelineContentFilters = TimelineContentFilters()
  private var ownDeviceState: PreferencesLoadState = .idle
  public var deviceState: PreferencesLoadState { deviceOwner?.deviceState ?? ownDeviceState }
  public private(set) var accountState: PreferencesLoadState = .idle
  public private(set) var account: AccountRef?
  private var deviceDisabledKeys: Set<PreferenceKey> = []
  private var accountDisabledKeys: Set<PreferenceKey> = []
  public var disabledKeys: Set<PreferenceKey> {
    (deviceOwner?.deviceDisabledKeys ?? deviceDisabledKeys).union(accountDisabledKeys)
  }
  private var ownSaving = false
  public var saving: Bool { (deviceOwner?.saving ?? false) || ownSaving }
  private var ownWriteFailed = false
  public var writeFailed: Bool { (deviceOwner?.writeFailed ?? false) || ownWriteFailed }
  private var ownTransferring = false
  public var transferring: Bool { (deviceOwner?.transferring ?? false) || ownTransferring }
  /// True when this instance is an account-scoped view sharing device state with a root model.
  public var isAccountScoped: Bool { deviceOwner != nil }
  @ObservationIgnored private let store: any PreferenceStoring
  @ObservationIgnored private let deviceOwner: PreferencesModel?
  @ObservationIgnored private var device: PreferenceSnapshot?
  @ObservationIgnored private var deviceEpoch = UUID()
  @ObservationIgnored private var accountValues: PreferenceSnapshot?
  @ObservationIgnored private var topicWriteUncertain = false
  @ObservationIgnored private var accountLoad: Task<Void, Never>?
  @ObservationIgnored private var accountFlight: AccountLoadFlight?
  @ObservationIgnored private var hasSelectedAccount = false
  @ObservationIgnored private var sharesInitialLoad = false
  @ObservationIgnored private var epoch = UUID()
  @ObservationIgnored private var worker: Task<Void, Never>?
  @ObservationIgnored private var queue: [Change] = []
  @ObservationIgnored private var pending: [Change: String] = [:]
  @ObservationIgnored private var writing: (Change, String)?
  @ObservationIgnored private var rawTranslationSkipLanguages =
    TranslationSkipLanguages().storedValue
  @ObservationIgnored private var rawTabBarConfiguration =
    TabBarConfiguration.defaultValue.storedValue
  @ObservationIgnored private var rawTimelineActionArrangement =
    TimelineActionArrangement.defaultValue.storedValue
  @ObservationIgnored private var rawNotificationViews = NotificationViews([])!.storedValue
  @ObservationIgnored private var rawNotificationMentionViews = NotificationViews([])!.storedValue
  @ObservationIgnored private var rawTimelineContentFilters = TimelineContentFilters().storedValue
  @ObservationIgnored private var rawTopicExclusions: String?
  private struct Change: Hashable {
    let scope: PreferenceScope
    let owner: AccountRef?
    let key: PreferenceKey
  }
  public init(store: any PreferenceStoring) {
    self.store = store
    deviceOwner = nil
  }
  private init(store: any PreferenceStoring, deviceOwner: PreferencesModel) {
    self.store = store
    self.deviceOwner = deviceOwner
  }
  /// Returns an account-scoped `PreferencesModel` sharing live device preferences with this root
  /// model while loading and storing account-scoped preferences independently for `owner`.
  public func scoped(for owner: AccountRef) -> PreferencesModel {
    let root = deviceOwner ?? self
    let child = PreferencesModel(store: root.store, deviceOwner: root)
    child.select(owner, sharedFlight: root.sharesInitialLoad ? root.accountFlight : nil)
    return child
  }
  /// Shares a single overlapping account load started by this root model during its first
  /// synchronous binding pass with any account-scoped child created for the same `AccountRef`
  /// inside `body`. Never retains results after the batch exits or shares retries/re-selections.
  package func withInitialAccountLoadSharing<Result>(_ body: () throws -> Result) rethrows -> Result
  {
    guard deviceOwner == nil, !hasSelectedAccount, !sharesInitialLoad else {
      return try body()
    }
    sharesInitialLoad = true
    defer { sharesInitialLoad = false }
    return try body()
  }
  deinit {
    worker?.cancel()
    accountLoad?.cancel()
  }
  public func loadDevice() async {
    if let deviceOwner {
      await deviceOwner.loadDevice()
      return
    }
    guard ownDeviceState != .loading, !ownTransferring else { return }
    let token = UUID()
    deviceEpoch = token
    ownDeviceState = .loading
    do {
      let snapshot = try await store.read(.device, owner: nil)
      guard deviceEpoch == token else { return }
      device = snapshot
      ownDeviceState = .ready
    } catch {
      guard deviceEpoch == token else { return }
      ownDeviceState = .failed
    }
    publish()
  }
  public func synchronize(_ owner: AccountRef) async { await store.synchronize(owner) }
  public func select(_ account: AccountRef?) {
    select(account, sharedFlight: nil)
  }
  private func select(_ account: AccountRef?, sharedFlight: AccountLoadFlight?) {
    guard self.account != account else { return }
    if hasSelectedAccount { sharesInitialLoad = false }
    self.account = account
    epoch = UUID()
    cancelAccountLoad()
    accountValues = nil
    topicWriteUncertain = false
    accountState = account == nil ? .idle : .loading
    publish()
    guard let account else { return }
    if deviceOwner == nil {
      hasSelectedAccount = true
    }
    let flight =
      if let sharedFlight, sharedFlight.account == account {
        sharedFlight
      } else {
        AccountLoadFlight(account: account, store: store)
      }
    accountFlight = flight
    let token = epoch
    accountLoad = Task { @MainActor [weak self, task = flight.task] in
      do {
        let result = try await task.value
        try Task.checkCancellation()
        self?.acceptAccount(result, token: token)
      } catch { self?.failAccount(token) }
    }
  }
  private func cancelAccountLoad() {
    accountLoad?.cancel()
    accountLoad = nil
    accountFlight = nil
  }
  public func retryAccount() {
    let owner = account
    account = nil
    select(owner)
  }
  private func acceptAccount(_ result: AccountLoadResult, token: UUID) {
    guard token == epoch else { return }
    accountValues = result.snapshot
    topicWriteUncertain = false
    accountState = .ready
    accountLoad = nil
    accountFlight = nil
    publish(preparedViews: result.preparedViews, preparedToken: token)
  }
  private func failAccount(_ token: UUID) {
    guard token == epoch else { return }
    accountState = .failed
    accountLoad = nil
    accountFlight = nil
    publish()
  }
  public func canWrite(_ key: PreferenceKey, owner: AccountRef? = nil) -> Bool {
    guard !transferring else { return false }
    if key.isDevice {
      return deviceState == .ready && !disabledKeys.contains(key)
    }
    return accountState == .ready && account == owner && owner != nil && !disabledKeys.contains(key)
  }
  public func set(_ key: PreferenceKey, value: String, owner: AccountRef? = nil) {
    if key.isDevice, let deviceOwner {
      deviceOwner.set(key, value: value, owner: nil)
      return
    }
    guard key.accepts(value), canWrite(key, owner: owner) else { return }
    enqueueValidated(key, value: value, owner: owner)
  }
  private func enqueueValidated(_ key: PreferenceKey, value: String, owner: AccountRef?) {
    let scope: PreferenceScope
    if key.isDevice {
      scope = .device
    } else if let owner {
      scope = .account(owner.id)
    } else {
      return
    }
    let change = Change(scope: scope, owner: key.isDevice ? nil : owner, key: key)
    pending[change] = value
    if !queue.contains(change) { queue.append(change) }
    if key == .showViews || key == .showShare, !timelineActionArrangement.isDefault {
      let target: TimelinePostAction = key == .showViews ? .views : .share
      if let synced = timelineActionArrangement.setting(target, visible: value == "on"),
        synced != timelineActionArrangement
      {
        let syncChange = Change(scope: .device, owner: nil, key: .timelineActionArrangement)
        pending[syncChange] = synced.storedValue
        if !queue.contains(syncChange) { queue.append(syncChange) }
      }
    }
    publish()
    guard worker == nil else { return }
    ownSaving = true
    worker = Task { @MainActor [weak self] in await self?.drain() }
  }
  public func notificationViews(for tab: NotificationTab) -> NotificationViews {
    tab == .all ? notificationViews : notificationMentionViews
  }
  public func viewedNotifications(_ ids: [String], owner: AccountRef, tab: NotificationTab = .all) {
    guard canWrite(tab.viewedKey, owner: owner) else { return }
    let previous = notificationViews(for: tab)
    let next = previous.viewing(ids)
    guard next != previous else { return }
    switch tab {
    case .all:
      rawNotificationViews = next.storedValue
      notificationViews = next
    case .mentions:
      rawNotificationMentionViews = next.storedValue
      notificationMentionViews = next
    }
    enqueueValidated(tab.viewedKey, value: next.storedValue, owner: owner)
  }
  public func setTopicExclusions(_ ids: [String], owner: AccountRef) {
    guard let exclusions = TopicExclusions(ids) else { return }
    set(.topicExclusions, value: exclusions.storedValue, owner: owner)
  }
  public func setTabBarConfiguration(_ configuration: TabBarConfiguration) {
    set(.tabBarTabs, value: configuration.storedValue)
  }
  public func setTimelineActionArrangement(_ arrangement: TimelineActionArrangement) {
    set(.timelineActionArrangement, value: arrangement.storedValue)
    let viewsValue = arrangement.isVisible(.views) ? "on" : "off"
    if (viewsValue == "on") != showViews { set(.showViews, value: viewsValue) }
    let shareValue = arrangement.isVisible(.share) ? "on" : "off"
    if (shareValue == "on") != showShare { set(.showShare, value: shareValue) }
  }
  private func drain() async {
    while !queue.isEmpty, !Task.isCancelled {
      let change = queue.removeFirst()
      guard let value = pending.removeValue(forKey: change) else { continue }
      writing = (change, value)
      do {
        let snapshot = try await store.write(
          value, key: change.key, scope: change.scope, owner: change.owner)
        if change.scope == .device {
          deviceEpoch = UUID()
          device = snapshot
          ownDeviceState = .ready
          ownWriteFailed = false
        } else if change.owner == account {
          epoch = UUID()
          cancelAccountLoad()
          accountValues = snapshot
          topicWriteUncertain = false
          accountState = .ready
          ownWriteFailed = false
        }
      } catch {
        if change.scope == .device || change.owner == account { ownWriteFailed = true }
        if [.topicExclusions, .hideForYou].contains(change.key), change.owner == account {
          // The write may have committed before its follow-up read failed. Reload before
          // choosing a feed, rather than assuming the old (possibly empty) choice still holds.
          topicWriteUncertain = true
        }
      }
      writing = nil
      publish()
    }
    worker = nil
    ownSaving = false
  }
  public func flush() async {
    if let deviceOwner { await deviceOwner.flush() }
    await worker?.value
  }
  /// The saved values as they stand, for display: an unrelated save under way does not hide
  /// them. Transfers still read `transferSnapshot`, which waits for pending saves.
  public func savedSnapshot(owner: AccountRef? = nil) -> PreferenceSnapshot? {
    if owner == nil, let deviceOwner { return deviceOwner.savedSnapshot(owner: nil) }
    if let owner {
      return owner == account && accountState == .ready ? accountValues : nil
    }
    return ownDeviceState == .ready ? device : nil
  }
  public func transferSnapshot(owner: AccountRef? = nil) throws -> PreferenceSnapshot {
    if owner == nil, let deviceOwner {
      return try deviceOwner.transferSnapshot(owner: nil)
    }
    guard !saving, !transferring else { throw PreferenceError.changed }
    if let owner {
      guard owner == account, accountState == .ready, let accountValues else {
        throw PreferenceError.superseded
      }
      return accountValues
    }
    guard ownDeviceState == .ready, let device else { throw PreferenceError.changed }
    return device
  }
  public func applyTransfer(
    _ values: [PreferenceKey: String], expected: PreferenceSnapshot, owner: AccountRef?
  )
    async throws -> PreferenceSnapshot
  {
    if owner == nil, let deviceOwner {
      return try await deviceOwner.applyTransfer(values, expected: expected, owner: nil)
    }
    _ = try transferSnapshot(owner: owner)
    guard expected.scope == (owner.map { .account($0.id) } ?? .device) else {
      throw PreferenceError.wrongScope
    }
    ownTransferring = true
    defer { ownTransferring = false }
    let token = epoch
    let snapshot = try await store.apply(values, expected: expected, owner: owner)
    if owner == nil {
      deviceEpoch = UUID()
      device = snapshot
    } else {
      guard token == epoch, owner == account else { throw PreferenceError.superseded }
      accountValues = snapshot
    }
    publish()
    return snapshot
  }
  private func publish(preparedViews: PreparedAccountViews? = nil, preparedToken: UUID? = nil) {
    func change(for key: PreferenceKey) -> Change? {
      if key.isDevice {
        return Change(scope: .device, owner: nil, key: key)
      }
      guard let account else { return nil }
      return Change(scope: .account(account.id), owner: account, key: key)
    }
    func isDirty(_ key: PreferenceKey) -> Bool {
      guard let change = change(for: key) else { return false }
      return pending[change] != nil || writing?.0 == change
    }
    func value(_ key: PreferenceKey) -> String {
      guard let change = change(for: key) else { return key.defaultValue }
      if let value = pending[change] { return value }
      if writing?.0 == change, let value = writing?.1 { return value }
      return (key.isDevice ? device : accountValues)?.value(key) ?? key.defaultValue
    }
    if deviceOwner == nil {
      ownAutomaticRefresh = value(.automaticRefresh) == "on"
      ownFollowingPosition =
        RefreshPosition(rawValue: value(.followingRefreshPosition)) ?? .keepPosition
      ownOtherPosition = RefreshPosition(rawValue: value(.otherRefreshPosition)) ?? .showNewest
      ownHomeReselection = HomeReselection(rawValue: value(.homeReselection)) ?? .topThenRefresh
      ownHomeChrome = HomeChrome(rawValue: value(.homeChrome)) ?? .titleAndTabs
      ownMediaAutoplay = MediaAutoplay(rawValue: value(.mediaAutoplay)) ?? .wifi
      ownVideoQuality = VideoQuality(rawValue: value(.videoQuality)) ?? .auto
      ownCloseVideoAtEnd = value(.closeVideoAtEnd) == "on"
      ownLandscapeVideoFullscreen = value(.landscapeVideoFullscreen) == "on"
      ownStripLinkTracking = value(.stripLinkTracking) == "on"
      ownInAppBrowser = value(.inAppBrowser) == "on"
      ownShowShare = value(.showShare) == "on"
      ownShowViews = value(.showViews) == "on"
      ownHideHomeComposer = value(.hideHomeComposer) == "on"
      ownPreviewTranslation = value(.previewTranslation) == "on"
      ownAutomaticTranslation = value(.automaticTranslation) == "on"
      ownTranslationDisplayMode =
        TranslationDisplayMode(rawValue: value(.translationDisplayMode)) ?? .translation
      ownTranslationTargetLanguage = value(.translationTargetLanguage)
      let rawSkip = value(.translationSkipLanguages)
      if rawTranslationSkipLanguages != rawSkip {
        rawTranslationSkipLanguages = rawSkip
        let next = TranslationSkipLanguages(storedValue: rawSkip) ?? TranslationSkipLanguages()
        if ownTranslationSkipLanguages != next { ownTranslationSkipLanguages = next }
      }
      ownAutoTranslateArticles = value(.autoTranslateArticles) == "on"
      ownTranslateAhead = value(.translateAhead) == "on"
      ownAutoTranslateTimelinePosts = value(.autoTranslateTimelinePosts) == "on"
      ownAutoTranslateReplies = value(.autoTranslateReplies) == "on"
      ownAutoTranslateQuotes = value(.autoTranslateQuotes) == "on"
      ownConfirmLike = value(.confirmLike) == "on"
      ownConfirmFollow = value(.confirmFollow) == "on"
      ownConfirmPost = value(.confirmPost) == "on"
      ownCountDisplay = CountDisplay(rawValue: value(.countDisplay)) ?? .compact
      ownPostSendDelay = PostSendDelay(rawValue: value(.postSendDelay)) ?? .off
      ownReadingDensity = ReadingDensity(rawValue: value(.readingDensity)) ?? .comfortable
      ownLineHeight = ReadingLineHeight(rawValue: value(.lineHeight)) ?? .standard
      ownAccentColor = AccentChoice(rawValue: value(.accentColor)) ?? .system
      ownMediaSize = MediaSize(rawValue: value(.mediaSize)) ?? .standard
      ownCollapseLongPosts = value(.collapseLongPosts) == "on"
      ownPostLineLimit = Int(value(.postLineLimit)) ?? PostLineLimit.defaultValue
      let rawTabs = value(.tabBarTabs)
      if rawTabBarConfiguration != rawTabs {
        rawTabBarConfiguration = rawTabs
        let next = TabBarConfiguration(storedValue: rawTabs) ?? .defaultValue
        if ownTabBarConfiguration != next { ownTabBarConfiguration = next }
      }
      let rawArrangement = value(.timelineActionArrangement)
      if rawTimelineActionArrangement != rawArrangement {
        rawTimelineActionArrangement = rawArrangement
        let next = TimelineActionArrangement(storedValue: rawArrangement) ?? .defaultValue
        if ownTimelineActionArrangement != next { ownTimelineActionArrangement = next }
      }
      ownShowAuthorHandle = value(.showAuthorHandle) == "on"
      ownShowVerificationBadge = value(.showVerificationBadge) == "on"
      ownHaptics = value(.haptics) == "on"
      ownShowSensitiveMedia = value(.showSensitiveMedia) == "on"
      ownCheckUpdatesOnLaunch = value(.checkUpdatesOnLaunch) == "on"
      ownAppearance = AppAppearance(rawValue: value(.appearance)) ?? .system
      ownTextSize = ReadingTextSize(rawValue: value(.textSize)) ?? .standard
      ownImageQuality = SavedImageQuality(rawValue: value(.imageQuality)) ?? .auto
      deviceDisabledKeys = Set(
        (device?.issues ?? []).filter { $0.reason == .unsupportedVersion }.map(\.key))
    }
    disclosureFilters = DisclosureFilters(
      hideAI: value(.hideAIPosts) == "on", hidePaid: value(.hidePaidPosts) == "on",
      keepFollowedAI: value(.keepFollowedAI) == "on",
      keepBookmarkedAI: value(.keepBookmarkedAI) == "on")
    // Never collect a query while the account's privacy choice is unknown.
    saveSearchHistory =
      accountState == .ready && value(.saveSearchHistory) == "on"
      && accountValues?.issues.contains(where: { $0.key == .saveSearchHistory }) == false
    hideRecommendedFollows = value(.hideRecommendedFollows) == "on"
    deduplicateHome = value(.deduplicateHome) == "on"
    hideForYou = value(.hideForYou) == "on"
    replySort = ReplySort(rawValue: value(.replySort)) ?? .relevance
    homeSort = HomeTimelineSort(rawValue: value(.homeSort)) ?? .ranked
    followingOrder = FollowingTimelineOrder(rawValue: value(.followingOrder)) ?? .latest
    searchFilter = SearchResultFilter(rawValue: value(.searchFilter)) ?? .top
    communitySort = CommunityTimelineSort(rawValue: value(.communitySort)) ?? .latest
    let matchingPrepared: PreparedAccountViews? =
      if let preparedViews, preparedToken == epoch, accountState == .ready,
        preparedViews.account == account
      {
        preparedViews
      } else {
        nil
      }
    let rawAllViews = value(.notificationViews)
    if rawNotificationViews != rawAllViews {
      rawNotificationViews = rawAllViews
      let next =
        if let prepared = matchingPrepared, !isDirty(.notificationViews),
          prepared.allRaw == rawAllViews
        {
          prepared.all
        } else {
          NotificationViews(storedValue: rawAllViews) ?? NotificationViews([])!
        }
      if notificationViews != next { notificationViews = next }
    }
    let rawMentionViews = value(.notificationMentionViews)
    if rawNotificationMentionViews != rawMentionViews {
      rawNotificationMentionViews = rawMentionViews
      let next =
        if let prepared = matchingPrepared, !isDirty(.notificationMentionViews),
          prepared.mentionsRaw == rawMentionViews
        {
          prepared.mentions
        } else {
          NotificationViews(storedValue: rawMentionViews) ?? NotificationViews([])!
        }
      if notificationMentionViews != next { notificationMentionViews = next }
    }
    let rawFilters = value(.timelineContentFilters)
    if rawTimelineContentFilters != rawFilters {
      rawTimelineContentFilters = rawFilters
      let next = TimelineContentFilters(storedValue: rawFilters) ?? TimelineContentFilters()
      if timelineContentFilters != next { timelineContentFilters = next }
    }
    if accountState == .ready, !topicWriteUncertain, let accountValues,
      !accountValues.issues.contains(where: { $0.key == .topicExclusions })
    {
      let rawTopics = accountValues.value(.topicExclusions)
      if rawTopicExclusions != rawTopics {
        rawTopicExclusions = rawTopics
        let next = TopicExclusions(storedValue: rawTopics)
        if topicExclusions != next { topicExclusions = next }
      }
    } else {
      rawTopicExclusions = nil
      if topicExclusions != nil { topicExclusions = nil }
    }
    accountDisabledKeys = Set(
      (accountValues?.issues ?? []).filter { $0.reason == .unsupportedVersion }.map(\.key))
  }
  public func enabled(_ key: PreferenceKey, owner: AccountRef? = nil) -> Bool {
    guard key.isDevice || (account == owner && owner != nil) else { return false }
    return switch key {
    case .confirmLike: confirmLike
    case .confirmFollow: confirmFollow
    case .confirmPost: confirmPost
    case .hideRecommendedFollows: hideRecommendedFollows
    case .deduplicateHome: deduplicateHome
    case .automaticRefresh: automaticRefresh
    case .closeVideoAtEnd: closeVideoAtEnd
    case .landscapeVideoFullscreen: landscapeVideoFullscreen
    case .stripLinkTracking: stripLinkTracking
    case .hideAIPosts: disclosureFilters.hideAI
    case .hidePaidPosts: disclosureFilters.hidePaid
    case .keepFollowedAI: disclosureFilters.keepFollowedAI
    case .keepBookmarkedAI: disclosureFilters.keepBookmarkedAI
    case .saveSearchHistory: saveSearchHistory
    case .inAppBrowser: inAppBrowser
    case .showShare: showShare
    case .showViews: showViews
    case .hideForYou: hideForYou
    case .hideHomeComposer: hideHomeComposer
    case .previewTranslation: previewTranslation
    case .automaticTranslation: automaticTranslation
    case .autoTranslateArticles: autoTranslateArticles
    case .translateAhead: translateAhead
    case .autoTranslateTimelinePosts: autoTranslateTimelinePosts
    case .autoTranslateReplies: autoTranslateReplies
    case .autoTranslateQuotes: autoTranslateQuotes
    case .collapseLongPosts: collapseLongPosts
    case .showAuthorHandle: showAuthorHandle
    case .showVerificationBadge: showVerificationBadge
    case .haptics: haptics
    case .showSensitiveMedia: showSensitiveMedia
    case .checkUpdatesOnLaunch: checkUpdatesOnLaunch
    default: false
    }
  }
  public func readingProjection(for owner: AccountRef, home: Bool, query: QueryIdentity)
    -> ReadingProjectionOptions
  {
    guard account == owner, accountState == .ready else {
      return ReadingProjectionOptions(hideRecommendedFollows: true, deduplicate: false)
    }
    var options = ReadingProjectionOptions(
      hideRecommendedFollows: hideRecommendedFollows, deduplicate: home && deduplicateHome)
    // Keep explicit visits (profiles, bookmarks and conversations) intact.
    if query.account == owner.id,
      [
        .home, .list, .community, .communityMedia, .communitySearch, .communitiesFeed,
        .communitiesExplore, .topic, .custom, .search,
      ].contains(query.timeline)
    {
      options.disclosures = disclosureFilters
    }
    return options
  }
  public func hiddenPostTypes(for query: QueryIdentity, owner: AccountRef) -> Set<TimelinePostType>
  {
    guard account == owner, query.account == owner.id, accountState == .ready else { return [] }
    return timelineContentFilters.hidden(in: query)
  }
  public func setHiddenPostTypes(
    _ hidden: Set<TimelinePostType>, for query: QueryIdentity, owner: AccountRef
  ) {
    guard query.account == owner.id, canWrite(.timelineContentFilters, owner: owner) else { return }
    guard let next = timelineContentFilters.setting(hidden, for: query) else {
      ownWriteFailed = true
      return
    }
    set(.timelineContentFilters, value: next.storedValue, owner: owner)
  }
  public func replySort(for owner: AccountRef) -> ReplySort {
    account == owner ? replySort : .relevance
  }
  public func homeQuery(for owner: AccountRef) -> QueryIdentity? {
    homeQuery(for: owner, sort: homeSort(for: owner))
  }
  /// The query for one of Home's timelines; Following takes `order` (its own query per order).
  public func homeQuery(
    for owner: AccountRef, sort: HomeTimelineSort, order: FollowingTimelineOrder = .latest
  ) -> QueryIdentity? {
    guard account == owner, accountState == .ready, !topicWriteUncertain,
      accountValues?.issues.contains(where: { $0.key == .hideForYou }) != true
    else { return nil }
    if sort == .ranked, hideForYou { return nil }
    if sort == .latest, order == .popular {
      return TimelineQuery.followingPopular(account: owner.id).cacheKey
    }
    let excluded: [String]
    if sort == .ranked {
      guard let topicExclusions else { return nil }
      excluded = topicExclusions.ids
    } else {
      excluded = []
    }
    return QueryIdentity(
      account: owner.id, timeline: .home, sort: sort.rawValue, excludedTopicIDs: excluded)
  }
  /// Home when the saved topic choices could not be read: the chosen order with whatever
  /// exclusions are known, so the timeline still opens while a notice offers to read them again.
  public func homeFallbackQuery(for owner: AccountRef) -> QueryIdentity? {
    homeFallbackQuery(for: owner, sort: homeSort(for: owner))
  }
  public func homeFallbackQuery(
    for owner: AccountRef, sort: HomeTimelineSort, order: FollowingTimelineOrder = .latest
  ) -> QueryIdentity? {
    guard account == owner, accountState != .loading else { return nil }
    if sort == .ranked, hideForYou { return nil }
    if sort == .latest, order == .popular {
      return TimelineQuery.followingPopular(account: owner.id).cacheKey
    }
    return QueryIdentity(
      account: owner.id, timeline: .home, sort: sort.rawValue,
      excludedTopicIDs: sort == .ranked ? topicExclusions?.ids ?? [] : [])
  }
  public func homeSort(for owner: AccountRef) -> HomeTimelineSort {
    account == owner ? (hideForYou ? .latest : homeSort) : .ranked
  }
  public func hidesForYou(for owner: AccountRef) -> Bool { account == owner && hideForYou }
  public func followingOrder(for owner: AccountRef) -> FollowingTimelineOrder {
    account == owner ? followingOrder : .latest
  }
  public func topicExclusions(for owner: AccountRef) -> TopicExclusions? {
    account == owner ? topicExclusions : nil
  }
  public func searchFilter(for owner: AccountRef) -> SearchResultFilter {
    account == owner ? searchFilter : .top
  }
  public func communitySort(for owner: AccountRef) -> CommunityTimelineSort {
    account == owner ? communitySort : .latest
  }
}
