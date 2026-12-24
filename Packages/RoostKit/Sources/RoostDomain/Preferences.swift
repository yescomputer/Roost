public import Foundation
public import RoostIdentity

public enum PreferenceScope: Sendable, Hashable, Codable {
  case device
  case account(AccountID)
  public var storageKey: String {
    switch self {
    case .device: "device"
    case .account(let id): "account:" + id.storageKey
    }
  }
}
/// System, light and dark follow the system colors; dim is a softer dark page and paper a
/// warm light page for long reading.
public enum AppAppearance: String, Sendable, CaseIterable, Codable {
  case system, light, dark, dim, paper
}
/// A few tints for buttons, links and selections; system keeps the app's own accent.
public enum AccentChoice: String, Sendable, CaseIterable, Codable {
  case system, indigo, teal, green, orange, pink
}
/// Compact keeps more posts on screen by capping inline media lower.
public enum MediaSize: String, Sendable, CaseIterable, Codable { case standard, compact }
/// Five steps of post text, each a fixed multiple of the Dynamic Type size.
public enum ReadingTextSize: String, Sendable, CaseIterable, Codable {
  case standard, medium, large, larger, extraLarge
  /// Standard, Larger and Largest keep the sizes the three earlier steps had (17, 20 and 22 pt
  /// at the default Dynamic Type size); the new steps fall between them.
  public var scale: Double {
    switch self {
    case .standard: 1
    case .medium: 18.5 / 17
    case .large: 20 / 17
    case .larger: 21 / 17
    case .extraLarge: 22 / 17
    }
  }
}
public enum SavedImageQuality: String, Sendable, CaseIterable, Codable {
  case auto, small, medium, large, original
}
public enum HomeTimelineSort: String, Sendable, CaseIterable, Codable { case ranked, latest }
/// The order of Home's Following timeline (the accounts the reader follows): newest first, or the
/// order X ranks the same posts in. Each order keeps its own posts, cursors and reading position.
public enum FollowingTimelineOrder: String, Sendable, CaseIterable, Codable { case latest, popular }
public enum SearchResultFilter: String, Sendable, CaseIterable, Codable {
  case top, latest, people, photos, videos, lists
}
public enum CommunityTimelineSort: String, Sendable, CaseIterable, Codable { case latest, top }
public enum MediaAutoplay: String, Sendable, CaseIterable, Codable { case wifi, always, never }
public enum VideoQuality: String, Sendable, CaseIterable, Codable { case auto, high, standard, low }
public enum MediaConnection: String, Sendable, Codable {
  case wifi, cellular, wired, other, unknown
}
public enum ReplySort: String, Sendable, CaseIterable, Codable {
  case relevance, recent, likes
  public var queryValue: String { self == .relevance ? "latest" : rawValue }
  public var rankingMode: String {
    switch self {
    case .relevance: "Relevance"
    case .recent: "Recency"
    case .likes: "Likes"
    }
  }
}
public enum RefreshPosition: String, Sendable, CaseIterable, Codable {
  case keepPosition, showNewest
}
public enum HomeReselection: String, Sendable, CaseIterable, Codable {
  case topThenRefresh, topAndRefresh, topThenReturn
}
public enum HomeChrome: String, Sendable, CaseIterable, Codable { case never, title, titleAndTabs }
public enum ReadingSwitch: String, Sendable, CaseIterable, Codable { case off, on }
public enum CountDisplay: String, Sendable, CaseIterable, Codable { case compact, full }
public enum PostSendDelay: String, Sendable, CaseIterable, Codable {
  case off = "0"
  case five = "5"
  case ten = "10"
  case thirty = "30"
  public var seconds: Int {
    switch self {
    case .off: 0
    case .five: 5
    case .ten: 10
    case .thirty: 30
    }
  }
}
public enum PreferenceDomain: Sendable, Equatable {
  case device
  case account
}

/// Typed descriptor for one preference key: scope, default value, wire encoding, and validation.
public struct Preference<Value: Sendable>: Sendable {
  public let key: PreferenceKey
  public let domain: PreferenceDomain
  public let defaultValue: Value
  private let encodeValue: @Sendable (Value) -> String
  private let decodeValue: @Sendable (String) -> Value?

  public init(
    _ key: PreferenceKey,
    domain: PreferenceDomain,
    default defaultValue: Value,
    encode: @escaping @Sendable (Value) -> String,
    decode: @escaping @Sendable (String) -> Value?
  ) {
    self.key = key
    self.domain = domain
    self.defaultValue = defaultValue
    encodeValue = encode
    decodeValue = decode
  }

  public init(
    _ key: PreferenceKey,
    domain: PreferenceDomain,
    default defaultValue: Value
  ) where Value: RawRepresentable, Value.RawValue == String {
    self.init(
      key, domain: domain, default: defaultValue, encode: \.rawValue,
      decode: Value.init(rawValue:))
  }

  public func encode(_ value: Value) -> String { encodeValue(value) }
  public func decode(_ raw: String) -> Value? { decodeValue(raw) }
  public func read(from snapshot: PreferenceSnapshot) -> Value {
    decodeValue(snapshot.value(key)) ?? defaultValue
  }

  public var erased: PreferenceDescriptor {
    PreferenceDescriptor(
      key: key,
      isDevice: domain == .device,
      defaultValue: encodeValue(defaultValue),
      normalize: { decodeValue($0).map(encodeValue) }
    )
  }
}

public struct PreferenceDescriptor: Sendable {
  public let key: PreferenceKey
  public let isDevice: Bool
  public let defaultValue: String
  private let normalizer: @Sendable (String) -> String?

  /// `normalize` returns the value as it would be written back, or nil when it is not valid.
  public init(
    key: PreferenceKey, isDevice: Bool, defaultValue: String,
    normalize: @escaping @Sendable (String) -> String?
  ) {
    self.key = key
    self.isDevice = isDevice
    self.defaultValue = defaultValue
    normalizer = normalize
  }

  public func accepts(_ value: String) -> Bool { normalizer(value) != nil }
  /// The value as Roost writes it: a saved or imported value that still reads, such as a tab bar
  /// naming a tab this version left out, comes back in the form it reads as.
  public func normalized(_ value: String) -> String? { normalizer(value) }
}

public enum PreferenceKey: String, Sendable, CaseIterable, Codable {
  case appearance, textSize, imageQuality, homeSort, followingOrder, searchFilter, communitySort
  case topicExclusions, notificationViews, notificationMentionViews, timelineContentFilters
  case hideAIPosts, hidePaidPosts, keepFollowedAI, keepBookmarkedAI, saveSearchHistory
  case stripLinkTracking
  case inAppBrowser, showShare, showViews, hideForYou, hideHomeComposer, previewTranslation,
    automaticTranslation
  case translationDisplayMode, translationTargetLanguage, translationSkipLanguages
  case autoTranslateTimelinePosts, autoTranslateReplies, autoTranslateQuotes, autoTranslateArticles,
    translateAhead
  case mediaAutoplay, videoQuality, closeVideoAtEnd, landscapeVideoFullscreen
  case replySort
  case hideRecommendedFollows, deduplicateHome, automaticRefresh, homeReselection, homeChrome
  case followingRefreshPosition, otherRefreshPosition
  case confirmLike, confirmFollow, confirmPost
  case countDisplay
  case postSendDelay
  case readingDensity, collapseLongPosts, postLineLimit
  case tabBarTabs
  case timelineActionArrangement, showAuthorHandle, showVerificationBadge
  case haptics, lineHeight, accentColor, mediaSize
  case showSensitiveMedia
  case checkUpdatesOnLaunch

  /// Single exhaustive table for scope, default value, and wire-value validation.
  public var descriptor: PreferenceDescriptor {
    switch self {
    case .appearance:
      Preference(self, domain: .device, default: AppAppearance.system).erased
    case .textSize:
      Preference(self, domain: .device, default: ReadingTextSize.standard).erased
    case .imageQuality:
      Preference(self, domain: .device, default: SavedImageQuality.auto).erased
    case .stripLinkTracking:
      Preference(self, domain: .device, default: ReadingSwitch.on).erased
    case .inAppBrowser:
      Preference(self, domain: .device, default: ReadingSwitch.off).erased
    case .showShare:
      Preference(self, domain: .device, default: ReadingSwitch.off).erased
    case .showViews:
      Preference(self, domain: .device, default: ReadingSwitch.on).erased
    case .hideHomeComposer:
      Preference(self, domain: .device, default: ReadingSwitch.off).erased
    case .previewTranslation:
      Preference(self, domain: .device, default: ReadingSwitch.on).erased
    case .automaticTranslation:
      Preference(self, domain: .device, default: ReadingSwitch.on).erased
    case .translationDisplayMode:
      Preference(self, domain: .device, default: TranslationDisplayMode.translation).erased
    case .translationTargetLanguage:
      Preference(
        self, domain: .device, default: TranslationTargetLanguage.appLocaleCode,
        encode: { $0 },
        decode: { TranslationTargetLanguage.accepts($0) ? $0 : nil }
      ).erased
    case .translationSkipLanguages:
      Preference(
        self, domain: .device, default: TranslationSkipLanguages(),
        encode: \.storedValue,
        decode: TranslationSkipLanguages.init(storedValue:)
      ).erased
    case .autoTranslateTimelinePosts, .autoTranslateArticles, .translateAhead:
      Preference(self, domain: .device, default: ReadingSwitch.on).erased
    case .autoTranslateReplies:
      Preference(self, domain: .device, default: ReadingSwitch.off).erased
    case .autoTranslateQuotes:
      Preference(self, domain: .device, default: ReadingSwitch.on).erased
    case .mediaAutoplay:
      Preference(self, domain: .device, default: MediaAutoplay.wifi).erased
    case .videoQuality:
      Preference(self, domain: .device, default: VideoQuality.auto).erased
    case .closeVideoAtEnd:
      Preference(self, domain: .device, default: ReadingSwitch.off).erased
    case .landscapeVideoFullscreen:
      Preference(self, domain: .device, default: ReadingSwitch.off).erased
    case .automaticRefresh:
      Preference(self, domain: .device, default: ReadingSwitch.on).erased
    case .followingRefreshPosition:
      Preference(self, domain: .device, default: RefreshPosition.keepPosition).erased
    case .otherRefreshPosition:
      Preference(self, domain: .device, default: RefreshPosition.showNewest).erased
    case .homeReselection:
      Preference(self, domain: .device, default: HomeReselection.topThenRefresh).erased
    case .homeChrome:
      Preference(self, domain: .device, default: HomeChrome.titleAndTabs).erased
    case .confirmLike:
      Preference(self, domain: .device, default: ReadingSwitch.off).erased
    case .confirmFollow:
      Preference(self, domain: .device, default: ReadingSwitch.off).erased
    case .confirmPost:
      Preference(self, domain: .device, default: ReadingSwitch.off).erased
    case .countDisplay:
      Preference(self, domain: .device, default: CountDisplay.compact).erased
    case .postSendDelay:
      Preference(self, domain: .device, default: PostSendDelay.off).erased
    case .readingDensity:
      Preference(self, domain: .device, default: ReadingDensity.comfortable).erased
    case .collapseLongPosts:
      Preference(self, domain: .device, default: ReadingSwitch.on).erased
    case .postLineLimit:
      Preference(
        self, domain: .device, default: PostLineLimit.defaultValue,
        encode: { String($0) },
        decode: { PostLineLimit.accepts($0) ? Int($0) : nil }
      ).erased
    case .tabBarTabs:
      Preference(
        self, domain: .device, default: TabBarConfiguration.defaultValue,
        encode: \.storedValue,
        decode: TabBarConfiguration.init(storedValue:)
      ).erased
    case .timelineActionArrangement:
      Preference(
        self, domain: .device, default: TimelineActionArrangement.defaultValue,
        encode: \.storedValue,
        decode: TimelineActionArrangement.init(storedValue:)
      ).erased
    case .showAuthorHandle:
      Preference(self, domain: .device, default: ReadingSwitch.on).erased
    case .showVerificationBadge:
      Preference(self, domain: .device, default: ReadingSwitch.on).erased
    case .haptics:
      Preference(self, domain: .device, default: ReadingSwitch.on).erased
    case .lineHeight:
      Preference(self, domain: .device, default: ReadingLineHeight.standard).erased
    case .accentColor:
      Preference(self, domain: .device, default: AccentChoice.system).erased
    case .mediaSize:
      Preference(self, domain: .device, default: MediaSize.standard).erased
    case .showSensitiveMedia:
      Preference(self, domain: .device, default: ReadingSwitch.on).erased
    case .checkUpdatesOnLaunch:
      Preference(self, domain: .device, default: ReadingSwitch.off).erased
    case .homeSort:
      Preference(self, domain: .account, default: HomeTimelineSort.ranked).erased
    case .followingOrder:
      Preference(self, domain: .account, default: FollowingTimelineOrder.latest).erased
    case .searchFilter:
      Preference(self, domain: .account, default: SearchResultFilter.top).erased
    case .communitySort:
      Preference(self, domain: .account, default: CommunityTimelineSort.latest).erased
    case .replySort:
      Preference(self, domain: .account, default: ReplySort.relevance).erased
    case .topicExclusions:
      Preference(
        self, domain: .account, default: "[]",
        encode: { $0 },
        decode: { TopicExclusions(storedValue: $0) != nil ? $0 : nil }
      ).erased
    case .notificationViews:
      Preference(
        self, domain: .account, default: "[]",
        encode: { $0 },
        decode: { NotificationViews(storedValue: $0) != nil ? $0 : nil }
      ).erased
    case .notificationMentionViews:
      Preference(
        self, domain: .account, default: "[]",
        encode: { $0 },
        decode: { NotificationViews(storedValue: $0) != nil ? $0 : nil }
      ).erased
    case .timelineContentFilters:
      Preference(
        self, domain: .account, default: TimelineContentFilters(),
        encode: \.storedValue,
        decode: TimelineContentFilters.init(storedValue:)
      ).erased
    case .hideForYou, .hideAIPosts, .hidePaidPosts, .keepFollowedAI, .keepBookmarkedAI:
      Preference(self, domain: .account, default: ReadingSwitch.off).erased
    case .hideRecommendedFollows, .saveSearchHistory:
      Preference(self, domain: .account, default: ReadingSwitch.on).erased
    case .deduplicateHome:
      Preference(self, domain: .account, default: ReadingSwitch.off).erased
    }
  }

  public var isDevice: Bool { descriptor.isDevice }
  public var defaultValue: String { descriptor.defaultValue }
  public func accepts(_ value: String) -> Bool { descriptor.accepts(value) }
  public func normalized(_ value: String) -> String? { descriptor.normalized(value) }
  public func accepts(_ scope: PreferenceScope) -> Bool {
    if case .device = scope { isDevice } else { !isDevice }
  }
}
public struct PreferenceIssue: Sendable, Equatable {
  public enum Reason: String, Sendable { case invalidValue, unsupportedVersion }
  public let key: PreferenceKey
  public let reason: Reason
  public init(key: PreferenceKey, reason: Reason) {
    self.key = key
    self.reason = reason
  }
}
public struct PreferenceSnapshot: Sendable, Equatable {
  public let scope: PreferenceScope
  public let values: [PreferenceKey: String]
  public let issues: [PreferenceIssue]
  public let revisions: [PreferenceKey: UUID]
  public init(
    scope: PreferenceScope, values: [PreferenceKey: String], issues: [PreferenceIssue] = [],
    revisions: [PreferenceKey: UUID] = [:]
  ) {
    self.scope = scope
    self.values = values
    self.issues = issues
    self.revisions = revisions
  }
  public func value(_ key: PreferenceKey) -> String { values[key] ?? key.defaultValue }
  public func canWrite(_ key: PreferenceKey) -> Bool {
    key.accepts(scope) && !issues.contains { $0.key == key && $0.reason == .unsupportedVersion }
  }
}
