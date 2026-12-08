public import Foundation
public import RoostDomain
public import RoostIdentity
public import RoostText
import Synchronization

public nonisolated struct UserRowModel: Sendable, Equatable {
  public let id: UserIdentity
  public let name: String
  public let username: String?
  public let avatar: URL?
  public let bio: String?
  public let followers: Int?
  public let following: Int?
  public var posts: Int? = nil
  public var bannerURL: URL? = nil
  public var location: String? = nil
  public var website: URL? = nil
  public var joinedAt: Date? = nil
  public var protected: Bool? = nil
  public var verified: Bool? = nil
  public var workExperience: [UserWorkExperience] = []
  public let available: Bool
  /// False when a referenced user has no supplied name/handle; a timeline fallback is not
  /// a complete author record for a standalone export.
  public var hasIdentityDetails: Bool = true
  /// Whether the account follows this user, where a response said.
  public var followed: Bool? = nil
  public var muted: Bool? = nil
  public var blocked: Bool? = nil
  public var wantsReposts: Bool? = nil
}
private nonisolated final class RowValueBox<Value: Sendable & Equatable>: Sendable, Equatable {
  let value: Value
  init(_ value: Value) { self.value = value }
  static func == (lhs: RowValueBox, rhs: RowValueBox) -> Bool {
    lhs === rhs || lhs.value == rhs.value
  }
}

public nonisolated struct QuoteRowModel: Sendable, Equatable {
  private nonisolated struct Fields: Sendable, Equatable {
    let id: PostIdentity?
    let author: String?
    let text: AttributedString?
    let script: TextScript?
    let available: Bool
    var username: String?
    var createdAt: Date?
    var revision: UInt64
    var counts: [PostCount: Int]
    var viewer: [PostViewerField: Bool]
    var exportContent: PostImageContent?
    var mediaWarning: PostMediaWarning?
    var possiblySensitive: Bool?
    var restrictions: EffectivePostRestrictions?
    var authorAvatar: URL?
    var media: [Media]
  }
  private var box: RowValueBox<Fields>
  private mutating func mutate(_ body: (inout Fields) -> Void) {
    var copy = box.value
    body(&copy)
    box = RowValueBox(copy)
  }

  public var id: PostIdentity? { box.value.id }
  public var author: String? { box.value.author }
  public var text: AttributedString? { box.value.text }
  /// Read once when the quote is made; quotes are short.
  var script: TextScript? { box.value.script }
  public var available: Bool { box.value.available }
  public var username: String? {
    get { box.value.username }
    set { mutate { $0.username = newValue } }
  }
  public var createdAt: Date? {
    get { box.value.createdAt }
    set { mutate { $0.createdAt = newValue } }
  }
  public var revision: UInt64 {
    get { box.value.revision }
    set { mutate { $0.revision = newValue } }
  }
  public var counts: [PostCount: Int] {
    get { box.value.counts }
    set { mutate { $0.counts = newValue } }
  }
  public var viewer: [PostViewerField: Bool] {
    get { box.value.viewer }
    set { mutate { $0.viewer = newValue } }
  }
  public var exportContent: PostImageContent? {
    get { box.value.exportContent }
    set { mutate { $0.exportContent = newValue } }
  }
  /// A warning on the quoted post; its media is never exported or opened unmasked.
  public var mediaWarning: PostMediaWarning? {
    get { box.value.mediaWarning }
    set { mutate { $0.mediaWarning = newValue } }
  }
  public var possiblySensitive: Bool? {
    get { box.value.possiblySensitive }
    set { mutate { $0.possiblySensitive = newValue } }
  }
  public var restrictions: EffectivePostRestrictions? {
    get { box.value.restrictions }
    set { mutate { $0.restrictions = newValue } }
  }
  public var appearance: PostAppearance? { restrictions?.appearance }
  /// The quoted author's avatar, shown small beside the name.
  public var authorAvatar: URL? {
    get { box.value.authorAvatar }
    set { mutate { $0.authorAvatar = newValue } }
  }
  /// The quoted post's media; a card shows a compact preview only where access allows it.
  public var media: [Media] {
    get { box.value.media }
    set { mutate { $0.media = newValue } }
  }

  public init(
    id: PostIdentity?,
    author: String?,
    text: AttributedString?,
    available: Bool,
    username: String? = nil,
    createdAt: Date? = nil,
    revision: UInt64 = 0,
    counts: [PostCount: Int] = [:],
    viewer: [PostViewerField: Bool] = [:],
    exportContent: PostImageContent? = nil,
    mediaWarning: PostMediaWarning? = nil,
    possiblySensitive: Bool? = nil,
    restrictions: EffectivePostRestrictions? = nil,
    authorAvatar: URL? = nil,
    media: [Media] = []
  ) {
    box = RowValueBox(
      Fields(
        id: id, author: author, text: text, script: text.map(TextScript.init),
        available: available, username: username,
        createdAt: createdAt, revision: revision, counts: counts, viewer: viewer,
        exportContent: exportContent, mediaWarning: mediaWarning,
        possiblySensitive: possiblySensitive, restrictions: restrictions,
        authorAvatar: authorAvatar, media: media))
  }

  public func mediaAccess(settings: SensitiveMediaSettings? = nil, revealed: Bool = false)
    -> MediaAccess
  {
    restrictions?.mediaAccess(settings: settings, revealed: revealed)
      ?? MediaAccess(
        warning: mediaWarning, isRevealed: revealed, available: available,
        possiblySensitive: possiblySensitive, settings: settings)
  }

  func interactionPost(owner: AccountRef) -> PostRowModel {
    PostRowModel(
      id: id, owner: owner, revision: revision, author: nil, text: text,
      createdAt: nil, counts: counts, media: [], quote: nil, repostedBy: nil,
      article: nil, available: available, viewer: viewer, restrictions: restrictions)
  }
}
/// Why a post is collapsed: the matching rule, where it came from and what it matched.
public nonisolated struct FilterNotice: Sendable, Equatable {
  public let rule: String
  public let source: String
  public let summary: String
}
public nonisolated struct PostRowModel: Sendable, Equatable {
  private nonisolated struct Fields: Sendable, Equatable {
    let id: PostIdentity?
    let owner: AccountRef
    let revision: UInt64
    let author: UserRowModel?
    let text: AttributedString?
    let createdAt: Date?
    let counts: [PostCount: Int]
    let media: [Media]
    let quote: QuoteRowModel?
    let repostedBy: String?
    var repostedByUser: UserIdentity?
    let article: ArticlePreview?
    let available: Bool
    var viewer: [PostViewerField: Bool]
    var translatable: Bool?
    var translation: PostTranslation?
    var textDocument: TextDocument?
    var card: PostCard?
    var filtered: FilterNotice?
    var replyTo: PostIdentity?
    var replyAuthor: UserIdentity?
    var replyHandle: String?
    var conversation: PostIdentity?
    var communityNote: CommunityNoteReading?
    var editHistory: PostEditHistory?
    var disclosure: ContentDisclosure?
    var mediaWarning: PostMediaWarning?
    var possiblySensitive: Bool?
    var restrictions: EffectivePostRestrictions?
    var conversationMuted: Bool?
    var conversationMuteReadVersion: PostProjectionVersion?
    var readOnlyHistory: Bool
    var isRepost: Bool
    var deletedByYou: Bool
  }
  /// Values derived only from the immutable `id`, `author` and `text`, computed on first use.
  /// Rows read them on every body pass; a copy made by `mutate` keeps them.
  private nonisolated struct Derived: Sendable {
    var textRevision: String??
    var canonicalLink: URL??
    /// Also depends on the reply fields; `mutate` drops it when they change.
    var reading: ReadingBody??
  }
  private nonisolated final class Box: Sendable, Equatable {
    let value: Fields
    let derived: Mutex<Derived>
    init(_ value: Fields, derived: Derived = Derived()) {
      self.value = value
      self.derived = Mutex(derived)
    }
    static func == (lhs: Box, rhs: Box) -> Bool {
      lhs === rhs || lhs.value == rhs.value
    }
  }
  private var box: Box
  private mutating func mutate(_ body: (inout Fields) -> Void) {
    var copy = box.value
    body(&copy)
    var derived = box.derived.withLock { $0 }
    if copy.replyTo != box.value.replyTo || copy.replyHandle != box.value.replyHandle {
      derived.reading = nil
    }
    box = Box(copy, derived: derived)
  }

  public var id: PostIdentity? { box.value.id }
  public var owner: AccountRef { box.value.owner }
  public var revision: UInt64 { box.value.revision }
  public var author: UserRowModel? { box.value.author }
  public var text: AttributedString? { box.value.text }
  public var createdAt: Date? { box.value.createdAt }
  /// Raw counts; views format them, so spoken labels can agree in number with each count.
  public var counts: [PostCount: Int] { box.value.counts }
  public var media: [Media] { box.value.media }
  public var quote: QuoteRowModel? { box.value.quote }
  public var repostedBy: String? { box.value.repostedBy }
  public var repostedByUser: UserIdentity? {
    get { box.value.repostedByUser }
    set { mutate { $0.repostedByUser = newValue } }
  }
  public var article: ArticlePreview? { box.value.article }
  public var available: Bool { box.value.available }
  /// The account's own like, repost and bookmark, where the response said.
  public var viewer: [PostViewerField: Bool] {
    get { box.value.viewer }
    set { mutate { $0.viewer = newValue } }
  }
  /// Whether X offers a translation for this account; nil when the response did not say.
  public var translatable: Bool? {
    get { box.value.translatable }
    set { mutate { $0.translatable = newValue } }
  }
  /// X's translation of the text shown, when the response carried one.
  public var translation: PostTranslation? {
    get { box.value.translation }
    set { mutate { $0.translation = newValue } }
  }
  public var textDocument: TextDocument? {
    get { box.value.textDocument }
    set { mutate { $0.textDocument = newValue } }
  }
  public var card: PostCard? {
    get { box.value.card }
    set { mutate { $0.card = newValue } }
  }
  /// Set when a warning rule matched; hiding rules remove the post from the page instead.
  public var filtered: FilterNotice? {
    get { box.value.filtered }
    set { mutate { $0.filtered = newValue } }
  }
  public var replyTo: PostIdentity? {
    get { box.value.replyTo }
    set { mutate { $0.replyTo = newValue } }
  }
  public var replyAuthor: UserIdentity? {
    get { box.value.replyAuthor }
    set { mutate { $0.replyAuthor = newValue } }
  }
  public var replyHandle: String? {
    get { box.value.replyHandle }
    set { mutate { $0.replyHandle = newValue } }
  }
  public var conversation: PostIdentity? {
    get { box.value.conversation }
    set { mutate { $0.conversation = newValue } }
  }
  public var communityNote: CommunityNoteReading? {
    get { box.value.communityNote }
    set { mutate { $0.communityNote = newValue } }
  }
  public var editHistory: PostEditHistory? {
    get { box.value.editHistory }
    set { mutate { $0.editHistory = newValue } }
  }
  /// The account's displayed content declarations, where a read stated them.
  public var disclosure: ContentDisclosure? {
    get { box.value.disclosure }
    set { mutate { $0.disclosure = newValue } }
  }
  /// A confirmed media content warning; the media is hidden until the reader reveals it.
  public var mediaWarning: PostMediaWarning? {
    get { box.value.mediaWarning }
    set { mutate { $0.mediaWarning = newValue } }
  }
  public var possiblySensitive: Bool? {
    get { box.value.possiblySensitive }
    set { mutate { $0.possiblySensitive = newValue } }
  }
  public var restrictions: EffectivePostRestrictions? {
    get { box.value.restrictions }
    set { mutate { $0.restrictions = newValue } }
  }
  public var appearance: PostAppearance? { restrictions?.appearance }
  public var conversationMuted: Bool? {
    get { box.value.conversationMuted }
    set { mutate { $0.conversationMuted = newValue } }
  }
  public var conversationMuteReadVersion: PostProjectionVersion? {
    get { box.value.conversationMuteReadVersion }
    set { mutate { $0.conversationMuteReadVersion = newValue } }
  }
  public var readOnlyHistory: Bool {
    get { box.value.readOnlyHistory }
    set { mutate { $0.readOnlyHistory = newValue } }
  }
  public var isRepost: Bool {
    get { box.value.isRepost }
    set { mutate { $0.isRepost = newValue } }
  }
  public var deletedByYou: Bool {
    get { box.value.deletedByYou }
    set { mutate { $0.deletedByYou = newValue } }
  }

  public init(
    id: PostIdentity?,
    owner: AccountRef,
    revision: UInt64,
    author: UserRowModel?,
    text: AttributedString?,
    createdAt: Date?,
    counts: [PostCount: Int],
    media: [Media],
    quote: QuoteRowModel?,
    repostedBy: String?,
    repostedByUser: UserIdentity? = nil,
    article: ArticlePreview?,
    available: Bool,
    viewer: [PostViewerField: Bool] = [:],
    translatable: Bool? = nil,
    translation: PostTranslation? = nil,
    textDocument: TextDocument? = nil,
    card: PostCard? = nil,
    filtered: FilterNotice? = nil,
    replyTo: PostIdentity? = nil,
    replyAuthor: UserIdentity? = nil,
    replyHandle: String? = nil,
    conversation: PostIdentity? = nil,
    communityNote: CommunityNoteReading? = nil,
    editHistory: PostEditHistory? = nil,
    disclosure: ContentDisclosure? = nil,
    mediaWarning: PostMediaWarning? = nil,
    possiblySensitive: Bool? = nil,
    restrictions: EffectivePostRestrictions? = nil,
    conversationMuted: Bool? = nil,
    conversationMuteReadVersion: PostProjectionVersion? = nil,
    readOnlyHistory: Bool = false,
    isRepost: Bool = false,
    deletedByYou: Bool = false
  ) {
    box = Box(
      Fields(
        id: id, owner: owner, revision: revision, author: author, text: text, createdAt: createdAt,
        counts: counts, media: media, quote: quote, repostedBy: repostedBy,
        repostedByUser: repostedByUser, article: article, available: available, viewer: viewer,
        translatable: translatable, translation: translation, textDocument: textDocument,
        card: card, filtered: filtered, replyTo: replyTo, replyAuthor: replyAuthor,
        replyHandle: replyHandle, conversation: conversation, communityNote: communityNote,
        editHistory: editHistory, disclosure: disclosure, mediaWarning: mediaWarning,
        possiblySensitive: possiblySensitive, restrictions: restrictions,
        conversationMuted: conversationMuted,
        conversationMuteReadVersion: conversationMuteReadVersion,
        readOnlyHistory: readOnlyHistory, isRepost: isRepost, deletedByYou: deletedByYou))
  }
  var visibleQuoteCount: Int? { counts[.quotes].flatMap { $0 > 0 ? $0 : nil } }
  /// The post's public address; built once per row value.
  var canonicalLink: URL? {
    if let cached = box.derived.withLock({ $0.canonicalLink }) { return cached }
    let link = id.flatMap { CanonicalLink.post($0, username: author?.username) }
    box.derived.withLock { $0.canonicalLink = .some(link) }
    return link
  }
  /// `Translation.revision(of:)` of the displayed text; hashed once per row value.
  var textRevision: String? {
    if let cached = box.derived.withLock({ $0.textRevision }) { return cached }
    let revision = text.map { RoostDomain.Translation.revision(of: String($0.characters)) }
    box.derived.withLock { $0.textRevision = .some(revision) }
    return revision
  }
  /// The text a row reads out, without the leading handle a reply repeats, and its script.
  var readingBody: ReadingBody? {
    if let cached = box.derived.withLock({ $0.reading }) { return cached }
    let body = text.map { ReadingBody(reading: $0, of: self) }
    box.derived.withLock { $0.reading = .some(body) }
    return body
  }
  var draggingLink: URL? { available && !readOnlyHistory ? canonicalLink : nil }
  public var readingMedia: [Media] {
    var seen: Set<MediaIdentity> = []
    return (media + (article?.body?.media ?? [])).filter { seen.insert($0.id).inserted }
  }
}

public nonisolated struct NotificationRowModel: Sendable, Equatable {
  public let text: AttributedString
  public let target: PostIdentity?
  public let icon: String?
  public let actors: [UserRowModel]
  public let createdAt: Date?
  public var contextText: AttributedString? = nil
  public var url: URL? = nil
  public var contextAppearance: PostAppearance? = nil
  /// Only complete single-actor, single-target metadata may use the local fallback.
  /// Multiple actors or targets already belong to one server-defined entry.
  public var canGroupLocally = false
}
public nonisolated enum TimelineRowContent: Sendable, Equatable {
  case post(PostRowModel)
  case user(UserRowModel)
  case list(ListSummary)
  case community(CommunitySummary)
  case topic(TopicTimelineSummary)
  case gap(LoadDirection)
  case notification(NotificationRowModel)
  case label(String)
  case trend(ExploreTrend)
  case tile(title: String, link: URL?)
  case unavailable(link: URL?)
}
extension TimelineRowContent {
  /// Plain notifications can omit metadata, including old cached or synthetic entries.
  public nonisolated static func notification(_ text: AttributedString, target: PostIdentity?)
    -> Self
  {
    .notification(
      NotificationRowModel(text: text, target: target, icon: nil, actors: [], createdAt: nil))
  }
}
public nonisolated struct TimelineChildRow: Sendable, Equatable, Identifiable {
  public let id: String
  public let content: TimelineRowContent
}
public nonisolated struct TimelineEntryRow: Sendable, Equatable, Identifiable {
  public let id: EntryIdentity
  public let pinned: Bool
  public let children: [TimelineChildRow]
  public let occurrences: [OccurrenceIdentity]
  public var unread: Bool? = nil
  public var purpose: TimelineModulePurpose? = nil
  public var moduleTitle: String? = nil
  public var connectsPeople: Bool? = nil
  public var preservesContext: Bool = false
  public var windowGaps: Set<String> = []
  /// Original wire entry identities represented by a locally grouped notification.
  public var notificationSources: [String] = []
  // The focal placement survives the local-detail entry being replaced by the thread.
  // Wire entry, child and occurrence identities still drive navigation and exposure.
  var focalChildID: String? = nil
}

public actor TimelineProjector {
  private struct CachedText: Sendable {
    let document: TextDocument
    let text: AttributedString
  }
  private var textCache = LRUCache<PostIdentity, CachedText>(capacity: 512)
  public init() {}
  /// Rules that hide a post remove it (and an entry left without children); warning rules keep
  /// the post and name the rule. A post's own text and author are checked, then its quote's.
  public func project(_ snapshot: TimelineSnapshot, filters: FilterRuleSet = .empty) throws
    -> [TimelineEntryRow]
  {
    var rows: [TimelineEntryRow] = []
    let positions = TimelineAppearanceIndex(entries: snapshot.state.entries)
    for entry in snapshot.state.entries {
      #if DEBUG
        TimelineProjectionWork.record?(.projectedEntry)
      #endif
      try Task.checkCancellation()
      var children: [TimelineChildRow]
      switch entry.content {
      case .item(let item):
        if ignoredContent(item, query: snapshot.state.query)
          || removedRepost(item, snapshot: snapshot)
        {
          continue
        }
        if snapshot.state.query.timeline == .home, hiddenOnHome(item, snapshot: snapshot) {
          continue
        }
        children = [
          TimelineChildRow(
            id: entry.id.entryID,
            content: row(item, entry: entry, child: nil, snapshot: snapshot, positions: positions))
        ]
      case .module(let items):
        children = items.filter {
          !ignoredContent($0.content, query: snapshot.state.query)
            && !removedRepost($0.content, snapshot: snapshot)
            && (snapshot.state.query.timeline != .home
              || !hiddenOnHome($0.content, snapshot: snapshot))
        }.map {
          TimelineChildRow(
            id: $0.id,
            content: row(
              $0.content, entry: entry, child: $0.id, snapshot: snapshot, positions: positions))
        }
        if !items.isEmpty, children.isEmpty { continue }
      }
      if !filters.isEmpty {
        let before = children.count
        children = children.compactMap { Self.filter($0, rules: filters) }
        if before > 0, children.isEmpty { continue }
      }
      let visible = entry.occurrences.filter { occurrence in
        children.contains { child in
          guard child.id == (occurrence.childID ?? entry.id.entryID),
            case .post(let post) = child.content
          else { return false }
          return post.available
        }
      }
      rows.append(
        TimelineEntryRow(
          id: entry.id, pinned: entry.pinned, children: children, occurrences: visible,
          unread: snapshot.state.unreadEntries[entry.id.entryID], purpose: entry.purpose,
          moduleTitle: entry.moduleTitle, connectsPeople: entry.connectsPeople,
          preservesContext: { if case .module = entry.content { true } else { false } }(),
          windowGaps: projectedGaps(
            snapshot.state.windowGaps[entry.id.entryID] ?? [], entry: entry, children: children)))
    }
    return rows
  }
  /// A hidden boundary child must not hide the omission between visible conversation parts.
  private func projectedGaps(
    _ gaps: Set<String>, entry: TimelineEntry, children: [TimelineChildRow]
  ) -> Set<String> {
    guard !gaps.isEmpty else { return [] }
    let ids: [String]
    switch entry.content {
    case .item: ids = [entry.id.entryID]
    case .module(let items): ids = items.map(\.id)
    }
    let visible = Set(children.map(\.id))
    var pending = false
    var result = Set<String>()
    for id in ids {
      if gaps.contains(id) { pending = true }
      if pending, visible.contains(id) {
        result.insert(id)
        pending = false
      }
    }
    return result
  }
  private func ignoredContent(_ item: TimelineItemContent, query: QueryIdentity) -> Bool {
    // Boundary cursors drive pagination, not rows. Retained terminal cursors must not
    // turn an empty directory into blank content or suppress its empty state.
    if case .cursor(let position, _) = item, position == .top || position == .bottom { return true }
    if [TimelineKind.user, .userName].contains(query.timeline), case .tile = item { return true }
    if case .unknown(let type, let link) = item {
      // Opaque frames have no reviewed content target. Keep their wire diagnostics,
      // without asking the reader to find an unidentified event on X.
      if ["TimelineMessagePrompt", "TimelineFrame"].contains(type) { return true }
      return [.explore, .exploreSegment, .newsStory, .connectPeople].contains(query.timeline)
        && link == nil
    }
    return false
  }
  private func removedRepost(_ item: TimelineItemContent, snapshot: TimelineSnapshot) -> Bool {
    guard case .post(_, let repost?) = item else { return false }
    return snapshot.removedReposts.contains(repost.outerPost)
  }
  private func hiddenOnHome(_ item: TimelineItemContent, snapshot: TimelineSnapshot) -> Bool {
    guard case .post(let reference, let repost) = item else { return false }
    let original = repost?.original ?? reference
    let authors = [original.identity.flatMap { snapshot.posts[$0]?.post.author }, repost?.actor]
      .compactMap { $0 }
    return authors.contains { author in
      let fields = snapshot.relationships[author]?.fields
      return fields?[.muted] == true || fields?[.blocked] == true
    }
  }
  nonisolated static func filter(_ child: TimelineChildRow, rules: FilterRuleSet)
    -> TimelineChildRow?
  {
    guard case .post(var post) = child.content, post.available else { return child }
    guard let match = subjects(post).lazy.compactMap({ rules.decision($0) }).first else {
      return child
    }
    switch match.rule.action {
    case .hide: return nil
    case .warn:
      post.filtered = FilterNotice(
        rule: match.rule.id, source: match.rule.source.id, summary: match.rule.expression.source)
      return TimelineChildRow(id: child.id, content: .post(post))
    }
  }
  nonisolated static func filter(_ child: TimelineChildRow, keywords: KeywordMatcher)
    -> TimelineChildRow?
  {
    guard case .post(let post) = child.content, post.available else { return child }
    return subjects(post).contains { $0.text.map(keywords.matches) == true } ? nil : child
  }
  /// Both filtering paths inspect exactly the same displayed body and visible quote.
  private nonisolated static func subjects(_ post: PostRowModel) -> [FilterSubject] {
    [
      FilterSubject(
        text: post.text.map { String($0.characters) }, authorName: post.author?.name,
        authorHandle: post.author?.username),
      post.quote.flatMap { quote in
        quote.available
          ? FilterSubject(text: quote.text.map { String($0.characters) }, authorName: quote.author)
          : nil
      },
    ].compactMap { $0 }
  }
  private func row(
    _ item: TimelineItemContent, entry: TimelineEntry, child: String?, snapshot: TimelineSnapshot,
    positions: TimelineAppearanceIndex
  ) -> TimelineRowContent {
    switch item {
    case .post(let reference, let repost):
      let occurrence = (repost?.original ?? reference).identity.map {
        OccurrenceIdentity(entry: entry.id, post: $0, sortIndex: entry.sortIndex, childID: child)
      }
      return .post(
        post(
          reference, repost: repost, occurrence: occurrence, snapshot: snapshot,
          positions: positions))
    case .user(let id):
      return .user(user(id, records: snapshot.users, relationships: snapshot.relationships))
    case .list(let summary): return .list(summary)
    case .community(let summary): return .community(summary)
    case .topic(let summary): return .topic(summary)
    case .cursor(let position, _):
      switch position {
      case .gap(let id): return .gap(.middle(id))
      case .showMore(let id): return .gap(.module(id))
      default: return .label("")
      }
    case .notification(let value):
      let context = value.targets.compactMap { reference -> EffectivePostRestrictions? in
        guard let id = reference.identity else { return nil }
        let occurrence = OccurrenceIdentity(
          entry: entry.id, post: id, sortIndex: entry.sortIndex, childID: child)
        return snapshot.effectiveRestrictions(
          appearance: PostAppearance(
            post: id, occurrence: occurrence, context: .notification,
            unavailable: { if case .present = reference { false } else { true } }()),
          positions: positions)
      }.first { $0.available }
      let text =
        value.message.map { TextRenderer.render($0).attributedString() }
        ?? AttributedString(String(localized: "Notification"))
      return .notification(
        NotificationRowModel(
          text: text,
          target: value.targets.compactMap(\.identity).first, icon: value.icon,
          actors: (value.actors ?? []).map { user($0, records: snapshot.users) },
          createdAt: value.createdAt,
          contextText: context?.content.flatMap { body($0) },
          url: value.url,
          contextAppearance: context?.appearance,
          canGroupLocally: value.actors?.count == 1 && value.targets.count <= 1
            && value.targets.allSatisfy { $0.identity != nil }))
    case .label(let label):
      if snapshot.state.query.timeline == .editHistory {
        if label == "Latest post" { return .label(String(localized: "Latest post")) }
        if label == "Version history" { return .label(String(localized: "Version history")) }
      }
      return .label(label)
    case .trend(let trend): return .trend(trend)
    case .tile(let title, let link): return .tile(title: title, link: link)
    case .unknown(_, let link): return .unavailable(link: link)
    }
  }
  private func user(
    _ id: UserIdentity, records: [UserIdentity: UserRecord],
    relationships: [UserIdentity: UserRelationship] = [:]
  ) -> UserRowModel {
    let value = records[id]
    let available: Bool
    if case .unavailable = value?.visibility { available = false } else { available = true }
    return UserRowModel(
      id: id,
      name: available
        ? value?.name ?? value?.username ?? String(localized: "Account")
        : String(localized: "Account unavailable"),
      username: available ? value?.username : nil, avatar: available ? value?.avatarURL : nil,
      bio: available ? value?.bio : nil, followers: available ? value?.followers : nil,
      following: available ? value?.following : nil, posts: available ? value?.posts : nil,
      bannerURL: available ? value?.bannerURL : nil,
      location: available ? value?.location : nil,
      website: available ? value?.website : nil,
      joinedAt: available ? value?.joinedAt : nil,
      protected: available ? value?.protected : nil,
      verified: available ? value?.verified : nil,
      workExperience: available ? (value?.workExperience ?? []) : [],
      available: available,
      hasIdentityDetails: value?.name?.isEmpty == false || value?.username?.isEmpty == false,
      followed: relationships[id]?.fields[.following],
      muted: relationships[id]?.fields[.muted], blocked: relationships[id]?.fields[.blocked],
      wantsReposts: relationships[id]?.fields[.wantsReposts])
  }
  private func body(_ projection: PostProjection) -> AttributedString? {
    let document: TextDocument
    switch projection.post.content {
    case .plain(let text), .note(let text): document = text
    case .article(let preview):
      return AttributedString(preview.title ?? preview.preview ?? String(localized: "Article"))
    case nil: return nil
    }
    if let cached = textCache.value(for: projection.post.id), cached.document == document {
      return cached.text
    }
    let text = TextRenderer.render(document).attributedString()
    textCache.insert(CachedText(document: document, text: text), for: projection.post.id)
    return text
  }
  private func post(
    _ reference: PostReference, repost: RepostContext?, occurrence: OccurrenceIdentity?,
    snapshot: TimelineSnapshot, positions: TimelineAppearanceIndex
  )
    -> PostRowModel
  {
    let actor = repost?.actor.map { id in
      let value = user(id, records: snapshot.users)
      return value.username.map { "@" + $0 } ?? value.name
    }
    let root = repost?.outerPost ?? reference.identity
    let restrictions = root.map {
      snapshot.effectiveRestrictions(
        appearance: PostAppearance(
          post: $0, occurrence: occurrence,
          context: snapshot.state.query.timeline == .editHistory
            ? .history
            : snapshot.state.query.timeline == .post ? .detail : .timeline,
          unavailable: { if case .present = reference { false } else { true } }()),
        positions: positions)
    }
    guard let restrictions, restrictions.available, let projection = restrictions.content else {
      return PostRowModel(
        id: restrictions?.content?.post.id ?? repost?.original.identity ?? reference.identity,
        owner: snapshot.binding.account, revision: 0,
        author: nil, text: nil, createdAt: nil, counts: [:], media: [], quote: nil,
        repostedBy: actor, repostedByUser: repost?.actor, article: nil, available: false,
        restrictions: restrictions, isRepost: repost != nil,
        deletedByYou: reference.identity.map { snapshot.deletedPosts.contains($0) } ?? false)
    }
    let value = projection.post
    let quote = value.quote.map { reference -> QuoteRowModel in
      let effective = reference.identity.map {
        snapshot.effectiveRestrictions(
          appearance: PostAppearance(
            post: $0, occurrence: restrictions.appearance.occurrence, context: .quote,
            ancestors: [restrictions.appearance.post],
            unavailable: { if case .present = reference { false } else { true } }()),
          positions: positions)
      }
      guard let effective, effective.available, let quoted = effective.content else {
        return QuoteRowModel(
          id: effective?.content?.post.id ?? reference.identity, author: nil, text: nil,
          available: false, restrictions: effective)
      }
      return QuoteRowModel(
        id: quoted.post.id,
        author: quoted.post.author.map { user($0, records: snapshot.users).name },
        text: body(quoted), available: true,
        username: quoted.post.author.flatMap { snapshot.users[$0]?.username },
        createdAt: quoted.post.createdAt, revision: quoted.revision,
        counts: quoted.post.counts, viewer: quoted.viewer.fields,
        exportContent: PostImageContent(
          id: quoted.post.id,
          author: quoted.post.author.map {
            user($0, records: snapshot.users, relationships: snapshot.relationships)
          }, text: body(quoted), createdAt: quoted.post.createdAt,
          media: quoted.post.media ?? [], card: quoted.post.card,
          article: quoted.post.articlePreview, available: true,
          deeperQuote: quoted.post.quote != nil),
        mediaWarning: effective.warning, possiblySensitive: effective.possiblySensitive,
        restrictions: effective,
        authorAvatar: quoted.post.author.flatMap { user($0, records: snapshot.users).avatar },
        media: quoted.post.media ?? [])
    }
    return PostRowModel(
      id: value.id, owner: snapshot.binding.account, revision: projection.revision,
      author: value.author.map {
        user($0, records: snapshot.users, relationships: snapshot.relationships)
      }, text: body(projection),
      createdAt: value.createdAt,
      counts: value.counts,
      media: value.media ?? [], quote: quote,
      repostedBy: actor, repostedByUser: repost?.actor, article: value.articlePreview,
      available: true,
      viewer: projection.viewer.fields, translatable: value.translatable,
      translation: value.translation,
      textDocument: {
        switch value.content {
        case .plain(let text), .note(let text): text
        default: nil
        }
      }(), card: value.card, replyTo: value.replyTo,
      replyAuthor: value.replyAuthor,
      replyHandle: value.replyAuthor.flatMap { snapshot.users[$0]?.username },
      conversation: value.conversation,
      communityNote: value.communityNote, editHistory: value.editHistory,
      disclosure: value.disclosure, mediaWarning: restrictions.warning,
      possiblySensitive: restrictions.possiblySensitive, restrictions: restrictions,
      conversationMuted: projection.viewer.conversationMuted,
      conversationMuteReadVersion: projection.conversationMuteReadVersion,
      readOnlyHistory: snapshot.state.query.timeline == .editHistory, isRepost: repost != nil)
  }
}
