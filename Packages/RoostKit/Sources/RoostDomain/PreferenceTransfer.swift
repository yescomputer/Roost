public import Foundation

/// The settings "Restore defaults" resets together, one group per settings page.
public enum PreferenceGroup: String, CaseIterable, Sendable {
  case account, appearance, postDisplay, translation, playback, browsing, posting
  public var keys: [PreferenceKey] {
    switch self {
    case .account:
      [
        .homeSort, .followingOrder, .searchFilter, .communitySort, .replySort, .hideForYou,
        .hideRecommendedFollows, .deduplicateHome, .hideAIPosts, .hidePaidPosts, .keepFollowedAI,
        .keepBookmarkedAI,
        .saveSearchHistory,
      ]
    case .appearance:
      [.appearance, .accentColor, .tabBarTabs]
    case .postDisplay:
      [
        .textSize, .countDisplay, .showShare, .showViews,
        .readingDensity, .lineHeight, .mediaSize, .collapseLongPosts, .postLineLimit,
        .timelineActionArrangement, .showAuthorHandle, .showVerificationBadge,
        .showSensitiveMedia,
      ]
    case .translation:
      [
        .previewTranslation, .automaticTranslation, .translationDisplayMode,
        .translationTargetLanguage, .translationSkipLanguages, .autoTranslateTimelinePosts,
        .autoTranslateReplies, .autoTranslateQuotes, .autoTranslateArticles, .translateAhead,
      ]
    case .playback:
      [.mediaAutoplay, .videoQuality, .imageQuality, .closeVideoAtEnd, .landscapeVideoFullscreen]
    case .browsing:
      [
        .inAppBrowser, .stripLinkTracking, .automaticRefresh, .followingRefreshPosition,
        .otherRefreshPosition,
        .homeReselection, .homeChrome, .hideHomeComposer,
      ]
    case .posting:
      [.confirmLike, .confirmFollow, .confirmPost, .postSendDelay, .haptics]
    }
  }
  public static var portableKeys: Set<PreferenceKey> { Set(allCases.flatMap(\.keys)) }
}

public enum PreferenceTransferError: Error, Sendable {
  case tooLarge, unsupportedFormat, invalidValue, forbiddenKey, wrongScope
}

/// Portable preferences contain no account identity, credentials or private content.
public struct PreferenceTransfer: Sendable {
  public enum Scope: String, Codable, Sendable { case device, account }
  public let scope: Scope
  public let values: [PreferenceKey: String]
  public let ignoredCount: Int
  public static let maximumBytes = 65_536
  private struct File: Codable {
    let format: String
    let version: Int
    let scope: Scope
    let values: [String: String]
  }
  public static func encode(_ snapshot: PreferenceSnapshot) throws -> Data {
    let scope: Scope = snapshot.scope == .device ? .device : .account
    let keys = PreferenceGroup.portableKeys.filter { $0.accepts(snapshot.scope) }
    guard !snapshot.issues.contains(where: { keys.contains($0.key) }),
      keys.allSatisfy({ $0.accepts(snapshot.value($0)) })
    else { throw PreferenceTransferError.invalidValue }
    let file = File(
      format: "roost-preferences", version: 1, scope: scope,
      values: Dictionary(uniqueKeysWithValues: keys.map { ($0.rawValue, snapshot.value($0)) }))
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(file)
    guard data.count <= maximumBytes else { throw PreferenceTransferError.tooLarge }
    return data
  }
  public static func decode(_ data: Data) throws -> Self {
    guard data.count <= maximumBytes else { throw PreferenceTransferError.tooLarge }
    let file = try JSONDecoder().decode(File.self, from: data)
    guard file.format == "roost-preferences", file.version == 1 else {
      throw PreferenceTransferError.unsupportedFormat
    }
    guard file.values.count <= 64 else { throw PreferenceTransferError.tooLarge }
    var values: [PreferenceKey: String] = [:]
    var ignored = 0
    for (name, value) in file.values {
      guard name.utf8.count <= 128, value.utf8.count <= 256 else {
        throw PreferenceTransferError.tooLarge
      }
      guard let key = PreferenceKey(rawValue: name) else {
        ignored += 1
        continue
      }
      guard PreferenceGroup.portableKeys.contains(key) else {
        throw PreferenceTransferError.forbiddenKey
      }
      guard key.isDevice == (file.scope == .device) else {
        throw PreferenceTransferError.wrongScope
      }
      guard let normalized = key.normalized(value) else {
        throw PreferenceTransferError.invalidValue
      }
      values[key] = normalized
    }
    return Self(scope: file.scope, values: values, ignoredCount: ignored)
  }
}
