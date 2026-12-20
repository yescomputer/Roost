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
public nonisolated struct QuoteRowModel: Sendable, Equatable, TranslationLanguageSource {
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
    var authorVerified: Bool?
    var media: [Media]
    var translatable: Bool?
    var translation: PostTranslation?
    var textDocument: TextDocument?
    var language: String?
  }
  private nonisolated struct Derived: Sendable {
    var textRevision: String??
    var sourceLanguage = SourceLanguageMemo.missing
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
    if copy.language != box.value.language
      || copy.translation?.sourceLanguage != box.value.translation?.sourceLanguage
    {
      derived.sourceLanguage = .missing
    }
    box = Box(copy, derived: derived)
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
  /// Whether X marks the quoted author as verified; the card's header shows the badge.
  public var authorVerified: Bool? {
    get { box.value.authorVerified }
    set { mutate { $0.authorVerified = newValue } }
  }
  /// The quoted post's media; a card shows a compact preview only where access allows it.
  public var media: [Media] {
    get { box.value.media }
    set { mutate { $0.media = newValue } }
  }
  public var translatable: Bool? {
    get { box.value.translatable }
    set { mutate { $0.translatable = newValue } }
  }
  public var translation: PostTranslation? {
    get { box.value.translation }
    set { mutate { $0.translation = newValue } }
  }
  public var textDocument: TextDocument? {
    get { box.value.textDocument }
    set { mutate { $0.textDocument = newValue } }
  }
  public var language: String? {
    get { box.value.language }
    set { mutate { $0.language = newValue } }
  }
  /// `Translation.revision(of:)` of the quoted text; hashed once per row value.
  var textRevision: String? {
    textRevision(using: RoostDomain.Translation.revision(of:))
  }
  func textRevision(using hash: (String) -> String) -> String? {
    if let cached = box.derived.withLock({ $0.textRevision }) { return cached }
    let revision = text.map { hash(String($0.characters)) }
    box.derived.withLock { $0.textRevision = .some(revision) }
    return revision
  }
  var sourceIdentity: SourceLanguageMemo.Identity {
    box.derived.withLock { $0.sourceLanguage.identity() }
  }

  var cachedSourceLanguage: String?? { box.derived.withLock { $0.sourceLanguage.value } }

  var sourceLanguageCacheTarget: SourceLanguageCacheTarget {
    { [weak box] result in
      box?.derived.withLock {
        $0.sourceLanguage = .resolved(result.language)
        if $0.textRevision == nil { $0.textRevision = .some(result.textRevision) }
      }
    }
  }

  var resolvedSourceLanguage: String? {
    if let known = TranslationLanguageDetector.knownSourceLanguage(
      declared: language, embeddedSource: translation?.sourceLanguage)
    {
      return known
    }
    return resolvedSourceLanguage { declared, embeddedSource, text in
      TranslationLanguageDetector.resolveSourceLanguage(
        declared: declared, embeddedSource: embeddedSource, text: text)
    }
  }
  func resolvedSourceLanguage(
    using resolve: (_ declared: String?, _ embeddedSource: String?, _ text: String?) -> String?
  ) -> String? {
    if let cached = box.derived.withLock({ $0.sourceLanguage.value }) { return cached }
    let raw = text.map { String($0.characters) }
    let resolved = resolve(language, translation?.sourceLanguage, raw)
    box.derived.withLock { $0.sourceLanguage = .resolved(resolved) }
    return resolved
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
    authorVerified: Bool? = nil,
    media: [Media] = [],
    translatable: Bool? = nil,
    translation: PostTranslation? = nil,
    textDocument: TextDocument? = nil,
    language: String? = nil
  ) {
    box = Box(
      Fields(
        id: id, author: author, text: text, script: text.map(TextScript.init),
        available: available, username: username,
        createdAt: createdAt, revision: revision, counts: counts, viewer: viewer,
        exportContent: exportContent, mediaWarning: mediaWarning,
        possiblySensitive: possiblySensitive, restrictions: restrictions,
        authorAvatar: authorAvatar, authorVerified: authorVerified, media: media,
        translatable: translatable,
        translation: translation, textDocument: textDocument, language: language))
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
public nonisolated struct PostRowModel: Sendable, Equatable, TranslationLanguageSource {
  private nonisolated struct Fields: Sendable, Equatable {
    let id: PostIdentity?
    let owner: AccountRef
    var revision: UInt64
    let author: UserRowModel?
    let text: AttributedString?
    let createdAt: Date?
    var counts: [PostCount: Int]
    let media: [Media]
    let quote: QuoteRowModel?
    let repostedBy: String?
    var repostedByUser: UserIdentity?
    let article: ArticlePreview?
    let available: Bool
    var viewer: [PostViewerField: Bool]
    var translatable: Bool?
    var translation: PostTranslation?
    var language: String?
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
    /// Also depends on `language` and `translation`; `mutate` drops it when they change.
    var sourceLanguage = SourceLanguageMemo.missing
    /// Normalized searchable text for loaded-post search; computed lazily only when searched.
    var loadedSearchDocument: LoadedPostSearch.Document?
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
    if copy.replyTo != box.value.replyTo || copy.replyHandle != box.value.replyHandle
      || copy.textDocument?.replyPrefix != box.value.textDocument?.replyPrefix
    {
      derived.reading = nil
    }
    if copy.language != box.value.language
      || copy.translation?.sourceLanguage != box.value.translation?.sourceLanguage
    {
      derived.sourceLanguage = .missing
    }
    if copy.card != box.value.card {
      derived.loadedSearchDocument = nil
    }
    box = Box(copy, derived: derived)
  }

  public var id: PostIdentity? { box.value.id }

  /// Returns `true` when `other` matches `self` in every rendered field except interaction-bar
  /// state (`counts`, `viewer`, `revision`), allowing a visible native cell to update only its
  /// action bar without reconfiguring the whole row or restarting media playback.
  func differsOnlyInInteractionState(from other: PostRowModel) -> Bool {
    if box === other.box { return true }
    let lr = box.value.restrictions
    let rr = other.box.value.restrictions
    guard (lr == nil) == (rr == nil),
      lr?.appearance == rr?.appearance,
      lr?.available == rr?.available,
      lr?.warning == rr?.warning,
      lr?.possiblySensitive == rr?.possiblySensitive,
      lr?.downloads == rr?.downloads
    else { return false }
    var lhs = box.value
    var rhs = other.box.value
    lhs.revision = 0
    rhs.revision = 0
    lhs.counts = [:]
    rhs.counts = [:]
    lhs.viewer = [:]
    rhs.viewer = [:]
    lhs.conversationMuteReadVersion = nil
    rhs.conversationMuteReadVersion = nil
    lhs.restrictions = nil
    rhs.restrictions = nil
    return lhs == rhs
  }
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
  /// Declared post language code when X provided one.
  public var language: String? {
    get { box.value.language }
    set { mutate { $0.language = newValue } }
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
    language: String? = nil,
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
        translatable: translatable, translation: translation, language: language,
        textDocument: textDocument,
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
  /// The text a row reads out, without automatic reply recipients, and its script.
  var readingBody: ReadingBody? {
    if let cached = box.derived.withLock({ $0.reading }) { return cached }
    let body = text.map { ReadingBody(reading: $0, of: self) }
    box.derived.withLock { $0.reading = .some(body) }
    return body
  }
  var sourceIdentity: SourceLanguageMemo.Identity {
    box.derived.withLock { $0.sourceLanguage.identity() }
  }

  var cachedSourceLanguage: String?? { box.derived.withLock { $0.sourceLanguage.value } }

  var sourceLanguageCacheTarget: SourceLanguageCacheTarget {
    { [weak box] result in
      box?.derived.withLock {
        $0.sourceLanguage = .resolved(result.language)
        if $0.textRevision == nil { $0.textRevision = .some(result.textRevision) }
      }
    }
  }

  var resolvedSourceLanguage: String? {
    if let known = TranslationLanguageDetector.knownSourceLanguage(
      declared: language, embeddedSource: translation?.sourceLanguage)
    {
      return known
    }
    return resolvedSourceLanguage { declared, embeddedSource, text in
      TranslationLanguageDetector.resolveSourceLanguage(
        declared: declared, embeddedSource: embeddedSource, text: text)
    }
  }
  func resolvedSourceLanguage(
    using resolve: (_ declared: String?, _ embeddedSource: String?, _ text: String?) -> String?
  ) -> String? {
    if let cached = box.derived.withLock({ $0.sourceLanguage.value }) { return cached }
    let raw = text.map { String($0.characters) }
    let resolved = resolve(language, translation?.sourceLanguage, raw)
    box.derived.withLock { $0.sourceLanguage = .resolved(resolved) }
    return resolved
  }
  /// Normalized searchable text of visible post body, author, article preview, available quote,
  /// and link card text; built lazily only when loaded-post search inspects this available post.
  func loadedSearchDocument(
    build: () -> LoadedPostSearch.Document
  ) -> LoadedPostSearch.Document {
    if let cached = box.derived.withLock({ $0.loadedSearchDocument }) { return cached }
    let built = build()
    if built.canCache {
      box.derived.withLock { $0.loadedSearchDocument = built }
    }
    return built
  }
  var hasLoadedSearchDocument: Bool {
    box.derived.withLock { $0.loadedSearchDocument != nil }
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
  /// Compact child-position to occurrence-index mapping prepared when the row is built off the
  /// main actor. Single-child and 1-to-1 aligned rows allocate no extra storage; sparse,
  /// reordered, or duplicate-ID modules retain only integer indices into `occurrences`.
  nonisolated enum ChildOccurrenceMapping: Sendable, Equatable {
    case none
    case aligned
    case single(Int)
    case indexed([Int])

    static func build(
      entryID: String, children: [TimelineChildRow], occurrences: [OccurrenceIdentity]
    ) -> Self {
      guard !children.isEmpty, !occurrences.isEmpty else { return .none }
      if children.count == 1 {
        let childID = children[0].id
        guard let match = occurrences.firstIndex(where: { ($0.childID ?? entryID) == childID })
        else { return .none }
        return match == 0 ? .aligned : .single(match)
      }
      var firstOccurrenceByChildID: [String: Int] = [:]
      firstOccurrenceByChildID.reserveCapacity(occurrences.count)
      for (occurrenceIndex, occurrence) in occurrences.enumerated() {
        let key = occurrence.childID ?? entryID
        if firstOccurrenceByChildID[key] == nil {
          firstOccurrenceByChildID[key] = occurrenceIndex
        }
      }
      var aligned = children.count <= occurrences.count
      var anyMatch = false
      var indices: [Int] = []
      if !aligned {
        indices.reserveCapacity(children.count)
      }
      for (childIndex, child) in children.enumerated() {
        let match = firstOccurrenceByChildID[child.id] ?? -1
        if match >= 0 { anyMatch = true }
        if aligned {
          if match != childIndex {
            aligned = false
            indices.reserveCapacity(children.count)
            for prefixIndex in 0..<childIndex {
              indices.append(prefixIndex)
            }
            indices.append(match)
          }
        } else {
          indices.append(match)
        }
      }
      if !anyMatch { return .none }
      return aligned ? .aligned : .indexed(indices)
    }
  }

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
  var foldedEntries: [EntryIdentity] = []
  /// Original wire entry identities represented by a locally grouped notification.
  public var notificationSources: [String] = []
  // The focal placement survives the local-detail entry being replaced by the thread.
  // Wire entry, child and occurrence identities still drive navigation and exposure.
  var focalChildID: String? = nil
  let childOccurrenceMapping: ChildOccurrenceMapping

  init(
    id: EntryIdentity,
    pinned: Bool,
    children: [TimelineChildRow],
    occurrences: [OccurrenceIdentity],
    unread: Bool? = nil,
    purpose: TimelineModulePurpose? = nil,
    moduleTitle: String? = nil,
    connectsPeople: Bool? = nil,
    preservesContext: Bool = false,
    windowGaps: Set<String> = [],
    notificationSources: [String] = [],
    focalChildID: String? = nil
  ) {
    self.id = id
    self.pinned = pinned
    self.children = children
    self.occurrences = occurrences
    self.unread = unread
    self.purpose = purpose
    self.moduleTitle = moduleTitle
    self.connectsPeople = connectsPeople
    self.preservesContext = preservesContext
    self.windowGaps = windowGaps
    self.notificationSources = notificationSources
    self.focalChildID = focalChildID
    self.childOccurrenceMapping = ChildOccurrenceMapping.build(
      entryID: id.entryID, children: children, occurrences: occurrences)
  }

  /// Returns the first occurrence matching the child at `index` in O(1), preserving first-match
  /// semantics for duplicate child IDs and `nil` fallback when no occurrence matches.
  func occurrence(forChildAt index: Int) -> OccurrenceIdentity? {
    guard children.indices.contains(index) else { return nil }
    switch childOccurrenceMapping {
    case .none:
      return nil
    case .aligned:
      return occurrences.indices.contains(index) ? occurrences[index] : nil
    case .single(let occurrenceIndex):
      return index == 0 && occurrences.indices.contains(occurrenceIndex)
        ? occurrences[occurrenceIndex] : nil
    case .indexed(let indices):
      guard indices.indices.contains(index) else { return nil }
      let occurrenceIndex = indices[index]
      return occurrences.indices.contains(occurrenceIndex) ? occurrences[occurrenceIndex] : nil
    }
  }
}
