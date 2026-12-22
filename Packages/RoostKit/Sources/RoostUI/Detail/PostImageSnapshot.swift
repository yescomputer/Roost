public import Foundation
public import RoostDomain
public import RoostIdentity
import RoostText
import SwiftUI

public nonisolated enum PostImageStyle: String, CaseIterable, Sendable, Equatable {
  case system
  case light
  case dark
  case paper
}

public nonisolated struct PostImageTranslation: Sendable, Equatable {
  public let text: String
  public let sourceLanguage: String?
  public let providerName: String?
  public init(text: String, sourceLanguage: String? = nil, providerName: String? = nil) {
    self.text = text
    self.sourceLanguage = sourceLanguage
    self.providerName = providerName
  }
  /// The translation as the post's row shows it: its links by the names the original gives them,
  /// never X's `t.co` addresses.
  init(_ shown: RoostDomain.Translation, original: TextDocument?) {
    self.init(
      text: String(shown.rendered(original: original).characters)
        .trimmingCharacters(in: .whitespacesAndNewlines),
      sourceLanguage: shown.detectedSource,
      providerName: shown.provider == RoostDomain.Translation.xProvider
        ? nil : (shown.providerDisplayName ?? shown.provider))
  }
}

public nonisolated struct PostImageRenderOptions: Sendable, Equatable {
  public var style: PostImageStyle
  public var includesTranslation: Bool
  public var showsQRCode: Bool
  public init(
    style: PostImageStyle = .system,
    includesTranslation: Bool = true,
    showsQRCode: Bool = false
  ) {
    self.style = style
    self.includesTranslation = includesTranslation
    self.showsQRCode = showsQRCode
  }
}

/// A static reading snapshot. Viewer actions and interaction counts are omitted; an active
/// revision-matched X translation may be included on demand. Quote content comes from the same
/// timeline snapshot, never from another account or a new read.
public nonisolated struct PostImageContent: Sendable, Equatable {
  private nonisolated struct Fields: Sendable, Equatable {
    let id: PostIdentity?
    let author: UserRowModel?
    let text: AttributedString?
    let createdAt: Date?
    let media: [Media]
    let card: PostCard?
    let article: ArticlePreview?
    let available: Bool
    let deeperQuote: Bool
    var incomplete: Bool
    var fallbackAuthor: String?
    var hiddenMediaWarning: PostMediaWarning?
    var appearance: PostAppearance?
    var translation: PostImageTranslation?
  }
  private nonisolated final class Box: Sendable, Equatable {
    let fields: Fields
    init(_ fields: Fields) { self.fields = fields }
    static func == (lhs: Box, rhs: Box) -> Bool {
      lhs === rhs || lhs.fields == rhs.fields
    }
  }
  private var box: Box
  private mutating func mutate(_ body: (inout Fields) -> Void) {
    var copy = box.fields
    body(&copy)
    box = Box(copy)
  }

  public var id: PostIdentity? { box.fields.id }
  public var author: UserRowModel? { box.fields.author }
  public var text: AttributedString? { box.fields.text }
  public var createdAt: Date? { box.fields.createdAt }
  public var media: [Media] { box.fields.media }
  public var card: PostCard? { box.fields.card }
  public var article: ArticlePreview? { box.fields.article }
  public var available: Bool { box.fields.available }
  public var deeperQuote: Bool { box.fields.deeperQuote }
  public var incomplete: Bool {
    get { box.fields.incomplete }
    set { mutate { $0.incomplete = newValue } }
  }
  public var fallbackAuthor: String? {
    get { box.fields.fallbackAuthor }
    set { mutate { $0.fallbackAuthor = newValue } }
  }
  /// A masked warning on this content's media. The export omits the images and draws this
  /// label instead; the quoted post cannot be revealed from its parent's export.
  public var hiddenMediaWarning: PostMediaWarning? {
    get { box.fields.hiddenMediaWarning }
    set { mutate { $0.hiddenMediaWarning = newValue } }
  }
  public var appearance: PostAppearance? {
    get { box.fields.appearance }
    set { mutate { $0.appearance = newValue } }
  }
  public var translation: PostImageTranslation? {
    get { box.fields.translation }
    set { mutate { $0.translation = newValue } }
  }

  public init(
    id: PostIdentity?,
    author: UserRowModel?,
    text: AttributedString?,
    createdAt: Date?,
    media: [Media],
    card: PostCard?,
    article: ArticlePreview?,
    available: Bool,
    deeperQuote: Bool,
    incomplete: Bool = false,
    fallbackAuthor: String? = nil,
    hiddenMediaWarning: PostMediaWarning? = nil,
    appearance: PostAppearance? = nil,
    translation: PostImageTranslation? = nil
  ) {
    box = Box(
      Fields(
        id: id, author: author, text: text, createdAt: createdAt, media: media, card: card,
        article: article, available: available, deeperQuote: deeperQuote, incomplete: incomplete,
        fallbackAuthor: fallbackAuthor, hiddenMediaWarning: hiddenMediaWarning,
        appearance: appearance, translation: translation))
  }
}

nonisolated struct PostImageSnapshot: Sendable, Equatable {
  let owner: AccountRef
  let revision: UInt64
  let post: PostImageContent
  let quote: PostImageContent?
  let repostedBy: String?
  init(
    _ row: PostRowModel, settings: SensitiveMediaSettings? = nil,
    translation: PostImageTranslation? = nil
  ) {
    owner = row.owner
    revision = row.revision
    let root = row.mediaAccess(settings: settings, revealed: false)
    let resolvedTranslation =
      translation
      ?? row.translation.flatMap { embedded in
        embedded.text.isEmpty
          ? nil
          : PostImageTranslation(
            RoostDomain.Translation(
              sourceRevision: "", text: embedded.text, detectedSource: embedded.sourceLanguage,
              provider: RoostDomain.Translation.xProvider), original: row.textDocument)
      }
    post = PostImageContent(
      id: row.id, author: row.author, text: row.text, createdAt: row.createdAt,
      media: root.isAllowed && row.author?.hasIdentityDetails == true && row.text != nil
        ? row.media : [], card: row.card, article: row.article,
      available: row.available, deeperQuote: false,
      hiddenMediaWarning: root.isMasked ? root.warning : nil, appearance: row.appearance,
      translation: resolvedTranslation)
    quote = row.quote.map { quoted in
      let access = quoted.mediaAccess(settings: settings, revealed: false)
      let content =
        quoted.exportContent
        ?? PostImageContent(
          id: quoted.id, author: nil, text: quoted.text, createdAt: nil, media: [], card: nil,
          article: nil, available: quoted.available, deeperQuote: false,
          incomplete: quoted.available, fallbackAuthor: quoted.author)
      guard
        access.isMasked || !access.isAllowed || content.author?.hasIdentityDetails != true
          || content.text == nil
      else {
        var resolved = content
        resolved.appearance = quoted.appearance
        return resolved
      }
      return PostImageContent(
        id: content.id, author: content.author, text: content.text,
        createdAt: content.createdAt, media: [], card: content.card, article: content.article,
        available: content.available, deeperQuote: content.deeperQuote,
        incomplete: content.incomplete, fallbackAuthor: content.fallbackAuthor,
        hiddenMediaWarning: access.warning, appearance: quoted.appearance,
        translation: content.translation)
    }
    repostedBy = row.repostedBy
  }
  var contents: [PostImageContent] { [post] + (quote.map { [$0] } ?? []) }
  var canonicalURL: URL? {
    post.id.flatMap { CanonicalLink.post($0, username: post.author?.username) }
  }
  var hasTranslation: Bool {
    contents.contains { $0.translation != nil }
  }
  var hasVideoOrGIF: Bool {
    contents.contains { content in
      content.media.contains { $0.kind == .video || $0.kind == .animatedGIF }
    }
  }
  struct Source: Sendable {
    let post: PostAppearance
    let includesMedia: Bool
  }
  var sources: [Source] {
    contents.compactMap { content in
      guard content.available, let id = content.id else { return nil }
      return Source(
        post: content.appearance ?? PostAppearance(post: id),
        includesMedia: content.hiddenMediaWarning == nil
          && content.author?.hasIdentityDetails == true && content.text != nil
          && (!content.media.isEmpty || content.card?.image != nil
            || content.card?.poll?.choices.contains(where: { $0.image != nil }) == true)
      )
    }
  }

  var characterCount: Int {
    characterCount(includesTranslation: true)
  }

  func characterCount(includesTranslation: Bool) -> Int {
    contents.reduce(repostedBy?.utf16.count ?? 0) { sum, value in
      let articleBlocks = value.article?.body?.blocks.map { Optional($0.text.rawText) } ?? []
      let strings =
        [
          value.author?.name, value.author?.username, value.fallbackAuthor,
          value.text.map { String($0.characters) },
          includesTranslation ? value.translation?.text : nil,
          value.article?.title, value.article?.preview,
          value.card?.title, value.card?.summary, value.card?.url.absoluteString,
          value.id.flatMap {
            CanonicalLink.post($0, username: value.author?.username)?.absoluteString
          },
        ] + articleBlocks + value.media.map(\.alt)
        + (value.card?.poll?.choices.map { Optional($0.label) } ?? [])
      return sum + strings.compactMap { $0 }.reduce(0) { $0 + $1.utf16.count }
    }
  }
}

struct PostImageExportRequest: Identifiable {
  let id = UUID()
  let snapshot: PostImageSnapshot
}
struct PostImageExportAction {
  let open: @MainActor (PostRowModel, PostImageTranslation?) -> Void
  init(open: @escaping @MainActor (PostRowModel, PostImageTranslation?) -> Void) {
    self.open = open
  }
  @MainActor func callAsFunction(
    _ post: PostRowModel, translation: PostImageTranslation? = nil
  ) {
    open(post, translation)
  }
}
