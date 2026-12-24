import Foundation
import RoostDomain
import RoostIdentity
import SwiftUI
import UniformTypeIdentifiers

nonisolated struct PreferenceDocument: FileDocument {
  static var readableContentTypes: [UTType] { [.json] }
  let data: Data
  init(data: Data) { self.data = data }
  init(configuration: ReadConfiguration) throws {
    guard let data = configuration.file.regularFileContents,
      data.count <= PreferenceTransfer.maximumBytes
    else {
      throw PreferenceTransferError.tooLarge
    }
    self.data = data
  }
  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: data)
  }
}

@MainActor @Observable final class PreferenceTransferModel {
  struct Preview: Identifiable {
    let id = UUID()
    let before: PreferenceSnapshot
    let values: [RoostDomain.PreferenceKey: String]
    let ignored: Int
  }
  let preferences: PreferencesModel
  let owner: AccountRef?
  var preview: Preview?
  private(set) var undo: Preview?
  var failed = false
  var applied = false
  init(preferences: PreferencesModel, owner: AccountRef?) {
    self.preferences = preferences
    self.owner = owner
  }
  func prepare(_ values: [RoostDomain.PreferenceKey: String], ignored: Int = 0) throws {
    let before = try preferences.transferSnapshot(owner: owner)
    guard values.keys.allSatisfy({ $0.accepts(before.scope) }) else {
      throw PreferenceTransferError.wrongScope
    }
    preview = Preview(
      before: before, values: values.filter { before.value($0.key) != $0.value }, ignored: ignored)
    failed = false
    applied = false
  }
  func load(_ data: Data) throws {
    let file = try PreferenceTransfer.decode(data)
    guard (file.scope == .account) == (owner != nil) else {
      throw PreferenceTransferError.wrongScope
    }
    try prepare(file.values, ignored: file.ignoredCount)
  }
  func apply() async {
    guard let preview else { return }
    do {
      let result = try await preferences.applyTransfer(
        preview.values, expected: preview.before, owner: owner)
      undo = Preview(
        before: result,
        values: Dictionary(
          uniqueKeysWithValues: preview.values.keys.map { ($0, preview.before.value($0)) }),
        ignored: 0)
      self.preview = nil
      applied = true
    } catch { failed = true }
  }
  func undoImport() async {
    guard let undo else { return }
    do {
      _ = try await preferences.applyTransfer(undo.values, expected: undo.before, owner: owner)
      self.undo = nil
      applied = false
    } catch { failed = true }
  }
  @concurrent nonisolated static func read(_ url: URL) async throws -> Data {
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: PreferenceTransfer.maximumBytes + 1) ?? Data()
    guard data.count <= PreferenceTransfer.maximumBytes else {
      throw PreferenceTransferError.tooLarge
    }
    return data
  }
}

/// One page for the settings backups and defaults: the account's settings and this device's
/// export and import as separate files, each checked against its own scope, and every page's
/// settings can be put back to their defaults.
struct PreferenceBackupView: View {
  let preferences: PreferencesModel
  let owner: AccountRef
  @State private var account: PreferenceTransferModel
  @State private var device: PreferenceTransferModel
  /// The scope the open importer or exporter works on.
  @State private var transferScope: PreferenceTransfer.Scope = .device
  @State private var importing = false
  @State private var exporting = false
  @State private var document: PreferenceDocument?
  @Environment(\.dismiss) private var dismiss
  #if canImport(UIKit)
    @Environment(\.readingAccount.composerAccount) private var composerAccount
  #endif

  init(preferences: PreferencesModel, owner: AccountRef) {
    self.preferences = preferences
    self.owner = owner
    _account = State(initialValue: PreferenceTransferModel(preferences: preferences, owner: owner))
    _device = State(initialValue: PreferenceTransferModel(preferences: preferences, owner: nil))
  }

  private func model(_ scope: PreferenceTransfer.Scope) -> PreferenceTransferModel {
    scope == .account ? account : device
  }

  private func scopeName(_ scope: PreferenceTransfer.Scope) -> String {
    guard scope == .account else { return String(localized: "This device") }
    #if canImport(UIKit)
      if let composerAccount, composerAccount.owner == owner,
        let username = composerAccount.username
      {
        return "@" + username
      }
    #endif
    return String(localized: "Current account")
  }

  private func isDefault(_ group: PreferenceGroup) -> Bool {
    let scopeOwner = group == .account ? owner : nil
    guard let snapshot = preferences.savedSnapshot(owner: scopeOwner) else { return true }
    return group.keys.allSatisfy { snapshot.value($0) == $0.defaultValue }
  }

  /// The review of whichever scope has changes waiting to be applied.
  private var review: Binding<BackupReview?> {
    Binding(
      get: {
        if let preview = account.preview { return BackupReview(scope: .account, preview: preview) }
        if let preview = device.preview { return BackupReview(scope: .device, preview: preview) }
        return nil
      },
      set: { value in
        if value == nil {
          account.preview = nil
          device.preview = nil
        }
      })
  }

  var body: some View {
    ReadingForm {
      transferSection(.account)
      transferSection(.device)
      Section("Restore defaults") {
        ForEach(PreferenceGroup.allCases, id: \.self) { group in
          Button {
            do {
              try model(group == .account ? .account : .device).prepare(
                Dictionary(uniqueKeysWithValues: group.keys.map { ($0, $0.defaultValue) }))
            } catch { model(group == .account ? .account : .device).failed = true }
          } label: {
            HStack {
              Text("Reset \(preferenceGroupTitle(group))")
              Spacer()
              if isDefault(group) { Text("Already default").foregroundStyle(.secondary) }
            }
          }
          .disabled(isDefault(group))
          .accessibilityIdentifier("backup-reset-" + group.rawValue)
        }
      }
    }
    // Another setting being saved does not lock this page; only a transfer under way does.
    .disabled(preferences.transferring)
    .accessibilityIdentifier("backup-settings")
    .navigationTitle("Backup and reset")
    .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
      let target = model(transferScope)
      switch result {
      case .success(let url):
        Task {
          do { try target.load(await PreferenceTransferModel.read(url)) } catch {
            target.failed = true
          }
        }
      case .failure: target.failed = true
      }
    }
    .fileExporter(
      isPresented: $exporting, document: document, contentType: .json,
      defaultFilename: transferScope == .device
        ? "Roost-Device-Settings" : "Roost-Account-Settings"
    ) { result in
      if case .failure = result { model(transferScope).failed = true }
    }
    .sheet(item: review) { review in
      reviewSheet(review)
    }
    .onChange(of: preferences.account) {
      if preferences.account != owner {
        account.preview = nil
        device.preview = nil
        dismiss()
      }
    }
  }

  /// One scope's export and import, with the result under the buttons that cause it.
  private func transferSection(_ scope: PreferenceTransfer.Scope) -> some View {
    let target = model(scope)
    return Section {
      // Text buttons, like the other actions on the page (Reset, Undo).
      Button("Export settings") {
        do {
          document = PreferenceDocument(
            data: try PreferenceTransfer.encode(
              preferences.transferSnapshot(owner: scope == .account ? owner : nil)))
          transferScope = scope
          exporting = true
        } catch { target.failed = true }
      }
      .accessibilityIdentifier("backup-export-" + scope.rawValue)
      Button("Import settings") {
        transferScope = scope
        importing = true
      }
      .accessibilityIdentifier("backup-import-" + scope.rawValue)
      if target.applied { StatusRow(tone: .success, Text("Settings applied")) }
      if target.undo != nil {
        Button("Undo settings change") { Task { await target.undoImport() } }
      }
      if target.failed {
        StatusRow(
          tone: .failure,
          Text(
            "Settings weren't changed. Check the file, account and current settings, then try again."
          ))
      }
    } header: {
      Text(verbatim: scopeName(scope))
    } footer: {
      if scope == .device {
        Text(
          "Includes this device's appearance, post display, playback, browsing and posting preferences. Accounts, history and drafts are excluded."
        )
      } else {
        Text(
          "Includes this account's timeline and search preferences. Sign-in, history and drafts are excluded."
        )
      }
    }
  }

  private func reviewSheet(_ review: BackupReview) -> some View {
    let target = model(review.scope)
    let preview = review.preview
    return NavigationStack {
      ReadingList {
        Section {
          ForEach(preview.values.keys.sorted(by: { $0.rawValue < $1.rawValue }), id: \.self) {
            key in
            VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
              Text(preferenceTitle(key))
              HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.inlineGap) {
                Text(preferenceValue(key, preview.before.value(key)))
                Image(systemName: "arrow.right").accessibilityLabel(Text("to"))
                Text(preferenceValue(key, preview.values[key] ?? key.defaultValue))
              }
              .font(.footnote).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
          }
          if preview.values.isEmpty { InlineState(empty: Text("No settings need to change")) }
        } header: {
          Text(verbatim: scopeName(review.scope))
        } footer: {
          if preview.ignored > 0 { Text("Unrecognized settings skipped: \(preview.ignored)") }
        }
        if target.failed {
          Section {
            StatusRow(
              tone: .failure,
              Text("Settings changed while you were reviewing. Close and preview again."))
          }
        }
      }.navigationTitle("Review settings changes")
        #if os(iOS)
          .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { ModalCloseButton { target.preview = nil } }
          ToolbarItem(placement: .confirmationAction) {
            ModalConfirmButton("Apply") { Task { await target.apply() } }
              .disabled(preview.values.isEmpty || preferences.transferring)
          }
        }
    }.interactiveDismissDisabled(preferences.transferring)
  }
}

/// Changes waiting in the review sheet, with the scope they belong to.
private struct BackupReview: Identifiable {
  let scope: PreferenceTransfer.Scope
  let preview: PreferenceTransferModel.Preview
  var id: UUID { preview.id }
}

func preferenceGroupTitle(_ group: PreferenceGroup) -> String {
  switch group {
  case .account: String(localized: "Timelines and search")
  case .appearance: String(localized: "Appearance")
  case .postDisplay: String(localized: "Post display")
  case .translation: String(localized: "Translation")
  case .playback: String(localized: "Playback and media")
  case .browsing: String(localized: "Browsing and navigation")
  case .posting: String(localized: "Posting and interactions")
  }
}

func preferenceTitle(_ key: RoostDomain.PreferenceKey) -> String {
  switch key {
  case .confirmLike: String(localized: "Confirm likes")
  case .confirmFollow: String(localized: "Confirm follows")
  case .confirmPost: String(localized: "Confirm posts")
  case .postSendDelay: String(localized: "Wait before sending")
  case .countDisplay: String(localized: "Number display")
  case .readingDensity: String(localized: "Reading density")
  case .collapseLongPosts: String(localized: "Collapse long posts")
  case .postLineLimit: String(localized: "Post preview lines")
  case .appearance: String(localized: "Theme")
  case .textSize: String(localized: "Post text size")
  case .imageQuality: String(localized: "Image quality")
  case .tabBarTabs: String(localized: "Bottom tab bar")
  case .showShare: String(localized: "Show share button")
  case .showViews: String(localized: "Show view counts")
  case .timelineActionArrangement: String(localized: "Post action bar")
  case .showAuthorHandle: String(localized: "Show @username")
  case .showVerificationBadge: String(localized: "Show verification badges")
  case .haptics: String(localized: "Haptic feedback")
  case .showSensitiveMedia: String(localized: "Show sensitive content")
  case .lineHeight: String(localized: "Line spacing")
  case .accentColor: String(localized: "Accent color")
  case .mediaSize: String(localized: "Media size")
  case .hideHomeComposer: String(localized: "Hide Home compose buttons")
  case .previewTranslation: String(localized: "Show translation in previews")
  case .automaticTranslation: String(localized: "Show translations by default")
  case .translationDisplayMode: String(localized: "Translation display")
  case .translationTargetLanguage: String(localized: "Target language")
  case .translationSkipLanguages: String(localized: "Skip source languages")
  case .autoTranslateArticles: String(localized: "Article paragraphs")
  case .translateAhead: String(localized: "Translate ahead")
  case .autoTranslateTimelinePosts: String(localized: "Timeline posts")
  case .autoTranslateReplies: String(localized: "Replies")
  case .autoTranslateQuotes: String(localized: "Quoted posts")
  case .mediaAutoplay: String(localized: "Autoplay videos and GIFs")
  case .videoQuality: String(localized: "Video playback quality")
  case .closeVideoAtEnd: String(localized: "Close video when it ends")
  case .landscapeVideoFullscreen: String(localized: "Open landscape videos fullscreen")
  case .stripLinkTracking: String(localized: "Remove tracking parameters")
  case .saveSearchHistory: String(localized: "Save search history")
  case .hideAIPosts: String(localized: "Hide AI-generated posts")
  case .hidePaidPosts: String(localized: "Hide paid partnerships")
  case .keepFollowedAI: String(localized: "Keep AI posts from accounts you follow")
  case .keepBookmarkedAI: String(localized: "Keep bookmarked AI posts")
  case .inAppBrowser: String(localized: "Open links in Roost")
  case .automaticRefresh: String(localized: "Automatically refresh posts")
  case .followingRefreshPosition: String(localized: "Following after refresh")
  case .otherRefreshPosition: String(localized: "Other feeds after refresh")
  case .homeReselection: String(localized: "Tap Home again")
  case .homeChrome: String(localized: "Hide bars while reading feeds")
  case .homeSort: String(localized: "Default Home timeline")
  case .followingOrder: String(localized: "Following order")
  case .searchFilter: String(localized: "Default search results")
  case .communitySort: String(localized: "Default community order")
  case .replySort: String(localized: "Default reply order")
  case .hideForYou: String(localized: "Hide For You")
  case .hideRecommendedFollows: String(localized: "Hide follow recommendations")
  case .deduplicateHome: String(localized: "Hide duplicate posts on Home")
  case .checkUpdatesOnLaunch: String(localized: "Check for updates on launch")
  default: String(localized: "Settings")
  }
}

func appTabTitleString(_ tab: AppTab) -> String {
  switch tab {
  case .home: String(localized: "Home")
  case .search: String(localized: "Search")
  case .notifications: String(localized: "Notifications")
  case .bookmarks: String(localized: "Bookmarks")
  case .messages: String(localized: "Messages")
  case .lists: String(localized: "Lists")
  case .communities: String(localized: "Communities")
  case .drafts: String(localized: "Drafts")
  case .history: String(localized: "History")
  case .likes: String(localized: "Likes (tab)")
  }
}

func appTabSystemImage(_ tab: AppTab) -> String {
  switch tab {
  case .home: "house"
  case .search: "magnifyingglass"
  case .notifications: "bell"
  case .bookmarks: "bookmark"
  case .messages: "envelope"
  case .lists: "list.bullet"
  case .communities: "person.3"
  case .drafts: "doc.text"
  case .history: "clock"
  case .likes: "heart"
  }
}

func timelinePostActionTitle(_ action: TimelinePostAction) -> String {
  switch action {
  case .reply: String(localized: "Reply")
  case .repost: String(localized: "Repost")
  case .like: String(localized: "Like")
  case .bookmark: String(localized: "Bookmark")
  case .views: String(localized: "Views")
  case .share: String(localized: "Share")
  }
}

func timelinePostActionSymbol(_ action: TimelinePostAction) -> String {
  switch action {
  case .reply: "bubble.left"
  case .repost: "arrow.2.squarepath"
  case .like: "heart"
  case .bookmark: "bookmark"
  case .views: "chart.bar"
  case .share: "square.and.arrow.up"
  }
}

func preferenceValue(_ key: RoostDomain.PreferenceKey, _ value: String) -> String {
  if key == .timelineActionArrangement {
    guard let arrangement = TimelineActionArrangement(storedValue: value) else {
      return String(localized: "Unavailable")
    }
    return arrangement.visibleActions.map(timelinePostActionTitle).joined(separator: " · ")
  }
  if key == .tabBarTabs {
    guard let configuration = TabBarConfiguration(storedValue: value) else {
      return String(localized: "Unavailable")
    }
    return configuration.tabs.map(appTabTitleString).joined(separator: " · ")
  }
  if key == .readingDensity {
    return switch ReadingDensity(rawValue: value) {
    case .compact: String(localized: "Compact layout")
    case .comfortable: String(localized: "Comfortable layout")
    case .spacious: String(localized: "Spacious layout")
    case nil: String(localized: "Unavailable")
    }
  }
  if key == .postLineLimit, let lines = Int(value) {
    return String(localized: "Show up to \(lines) lines")
  }
  if key == .lineHeight {
    return switch ReadingLineHeight(rawValue: value) {
    case .compact: String(localized: "Tight")
    case .standard: String(localized: "Standard")
    case .relaxed: String(localized: "Relaxed")
    case nil: String(localized: "Unavailable")
    }
  }
  if key == .appearance, value == "dim" { return String(localized: "Dim") }
  if key == .appearance, value == "paper" { return String(localized: "Paper") }
  if key == .accentColor, let choice = AccentChoice(rawValue: value) {
    return switch choice {
    case .system: String(localized: "Blue")
    case .indigo: String(localized: "Indigo")
    case .teal: String(localized: "Teal")
    case .green: String(localized: "Green")
    case .orange: String(localized: "Orange")
    case .pink: String(localized: "Pink")
    }
  }
  if key == .mediaSize, value == "compact" { return String(localized: "Compact media") }
  if key == .mediaSize, value == "standard" { return String(localized: "Standard") }
  if key == .textSize, value == "medium" { return String(localized: "Slightly larger") }
  if key == .textSize, value == "larger" { return String(localized: "Much larger") }
  if key == .homeSort, value == "latest" { return String(localized: "Following") }
  if key == .followingOrder, value == "popular" {
    return String(localized: "Popular (Following order)")
  }
  if key == .textSize, value == "large" { return String(localized: "Larger") }
  if key == .textSize, value == "extraLarge" { return String(localized: "Largest") }
  if key == .postSendDelay, let delay = PostSendDelay(rawValue: value) {
    return delay == .off ? String(localized: "Off") : String(localized: "\(delay.seconds) seconds")
  }

  if key == .translationDisplayMode {
    return switch TranslationDisplayMode(rawValue: value) {
    case .translation: String(localized: "Translation only")
    case .bilingual: String(localized: "Bilingual")
    case .original: String(localized: "Original only")
    case nil: String(localized: "Unavailable")
    }
  }
  if key == .translationTargetLanguage {
    if value == TranslationTargetLanguage.appLocaleCode {
      return String(localized: "Follow app language")
    }
    return Locale.current.localizedString(forIdentifier: value) ?? value
  }
  if key == .translationSkipLanguages {
    guard let skipped = TranslationSkipLanguages(storedValue: value) else {
      return String(localized: "Unavailable")
    }
    if skipped.codes.isEmpty { return String(localized: "None") }
    return skipped.codes.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 }
      .joined(separator: " · ")
  }
  if key == .homeChrome, value == "never" { return String(localized: "Keep bars visible") }
  if key == .videoQuality, value == "standard" { return String(localized: "Standard definition") }
  return switch value {
  case "lists": String(localized: "Lists")
  case "compact": String(localized: "Compact numbers")
  case "full": String(localized: "Full numbers")
  case "on": String(localized: "On")
  case "off": String(localized: "Off")
  case "system": String(localized: "System")
  case "light": String(localized: "Light")
  case "dark": String(localized: "Dark")
  case "auto": String(localized: "Automatic")
  case "standard": String(localized: "Standard")
  case "large": String(localized: "Large")
  case "extraLarge": String(localized: "Extra large")
  case "small": String(localized: "Small")
  case "medium": String(localized: "Medium")
  case "original": String(localized: "Original")
  case "wifi": String(localized: "Wi-Fi only")
  case "always": String(localized: "Always")
  case "never": String(localized: "Never")
  case "high": String(localized: "High definition")
  case "low": String(localized: "Smooth")
  case "ranked": String(localized: "For You")
  case "latest": String(localized: "Latest")
  case "top": String(localized: "Top")
  case "people": String(localized: "People")
  case "photos": String(localized: "Photos")
  case "videos": String(localized: "Videos")
  case "relevance": String(localized: "Most relevant")
  case "recent": String(localized: "Most recent")
  case "likes": String(localized: "Most liked")
  case "keepPosition": String(localized: "Keep reading position")
  case "showNewest": String(localized: "Go to newest posts")
  case "topThenRefresh": String(localized: "Top, then refresh")
  case "topAndRefresh": String(localized: "Top and refresh")
  case "topThenReturn": String(localized: "Top, then back")
  case "title": String(localized: "Title bar")
  case "titleAndTabs": String(localized: "Title and tab bars")
  default: String(localized: "Unavailable")
  }
}
