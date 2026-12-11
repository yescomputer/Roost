import Foundation
public import RoostDomain
import RoostIdentity
import RoostMedia
import RoostText
import SwiftUI

enum PostTranslationState: Equatable {
  case idle, translating
  case translated(RoostDomain.Translation)
  case unavailable, failed

  /// The translation to show under a post whose displayed text has `textRevision`. The same
  /// post can change its text while keeping its identity (MODEL-07); a translation of the
  /// earlier text is then not shown.
  func visibleTranslation(for textRevision: String?) -> RoostDomain.Translation? {
    guard case .translated(let result) = self, let textRevision, result.applies(to: textRevision)
    else { return nil }
    return result
  }
  /// Whether the post shows something about a translation that Hide would take away.
  func isShowing(for textRevision: String?) -> Bool {
    switch self {
    case .idle: false
    case .translated: visibleTranslation(for: textRevision) != nil
    case .translating, .unavailable, .failed: true
    }
  }
}

/// Visibility, exposure and scene state change on every scroll and tab switch. Reading them
/// here instead of in the post keeps those changes from rebuilding the whole post.
struct PostTranslationLifecycle: ViewModifier {
  let translation: PostTranslationModel
  let input: PostTranslationInput
  let previewOnly: Bool
  let pageOwned: Bool
  @State private var visible = false
  @Environment(\.timelineExposureEnabled) private var exposureEnabled
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.readingServices.postTranslator) private var translator
  private var current: PostTranslationInput {
    PostTranslationInput(
      request: input.request, embedded: input.embedded, automatic: input.automatic,
      eligible: input.eligible,
      active: input.active && visible && exposureEnabled && scenePhase == .active)
  }
  func body(content: Content) -> some View {
    content
      .onScrollVisibilityChange(threshold: 0.1) { visible = $0 }
      .onChange(of: current, initial: true) { translation.update(current) }
      .task(id: current) {
        translation.update(current)
        guard current.active, current.automatic else { return }
        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        translation.startAutomatically()
      }
      .task(id: translation.attempt) {
        if !previewOnly, !pageOwned { await translation.run(using: translator) }
      }
      .onDisappear { if !pageOwned { translation.suspend() } }
  }
}

/// One press of Translate or Retry; a retry of the same post is a new attempt.
struct DeletePostAction {
  /// True once X confirmed the deletion.
  let perform: @MainActor (PostRowModel) async -> Bool
}

struct PostTranslationAttempt: Equatable {
  let id = UUID()
  let request: PostTranslationRequest
  let automatic: Bool
  var forceRefresh = false
}

extension EnvironmentValues {
  /// X's own translation (D9); nil where no account can ask X.
  /// The account's likes, reposts and bookmarks; nil where the page cannot change them.
  /// Deletes the account's own post; nil where the account cannot.
  /// Follows and unfollows other accounts; nil where the account cannot.
}

struct PostBodySelection: ViewModifier {
  let enabled: Bool
  func body(content: Content) -> some View {
    if enabled { content.textSelection(.enabled) } else { content }
  }
}

/// Read-only content labels on a post row or detail. Detection is not shown as the author's
/// declaration, and an unknown declaration never becomes a paid-promotion claim.
struct PostDisclosureLabels: View {
  let disclosure: ContentDisclosure

  var body: some View {
    if let ai = disclosure.aiLabel {
      Label(
        ai == .declaredByAuthor
          ? String(localized: "Made with AI") : String(localized: "AI-generated content"),
        systemImage: "sparkles"
      )
      .font(.footnote).foregroundStyle(.secondary)
      .accessibilityIdentifier(
        ai == .declaredByAuthor
          ? "post-disclosure-ai"
          : ai == .detected ? "post-disclosure-ai-detected" : "post-disclosure-ai-unspecified")
    }
    if disclosure.paidPromotion {
      Label("Paid partnership", systemImage: "dollarsign.circle")
        .font(.footnote).foregroundStyle(.secondary)
        .accessibilityIdentifier("post-disclosure-paid")
    }
  }
}

/// The default mask for a post whose media carries a confirmed content warning. It hides only
/// the media; the author, text, declarations and owner menu stay available.
struct PostMediaWarningMask: View {
  let warning: PostMediaWarning
  let show: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      Label(
        warning.title ?? String(localized: "Content warning"),
        systemImage: "eye.slash"
      ).font(.headline).accessibilityIdentifier("post-media-warning")
      if let text = warning.text {
        Text(text).font(.subheadline).foregroundStyle(.secondary)
      }
      Button(action: show) {
        Text("Show").minimumTapTarget(alignment: .leading)
      }
      .accessibilityIdentifier("post-media-warning-show")
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding()
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: ReadingStyle.cardRadius))
  }
}

/// Read-only attribution a media entry declares: the people the author tagged and the post a
/// Post Video attachment came from. Each opens the identity the response named.
struct MediaAttributionLine: View {
  let media: Media
  @Environment(\.openRoute) private var openRoute

  var body: some View {
    if (media.taggedUsers?.isEmpty == false) || media.sourceVideo != nil {
      VStack(alignment: .leading, spacing: 2) {
        if let people = media.taggedUsers, !people.isEmpty {
          ViewThatFits(in: .horizontal) {
            HStack(spacing: ReadingStyle.columnSpacing) {
              tagTitle
              taggedPeople(people)
            }
            VStack(alignment: .leading, spacing: 0) {
              tagTitle
              taggedPeople(people)
            }
          }.font(.caption).foregroundStyle(.secondary)
        }
        if let source = media.sourceVideo {
          Button {
            openRoute?.open(.post(source.post))
          } label: {
            HStack(spacing: 4) {
              Image(systemName: "video")
              if let username = source.username {
                Text("Video from")
                Text("@" + username)
              } else {
                Text("Video from another post")
              }
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
          .accessibilityIdentifier("post-media-source-" + source.post.postID)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4)
    }
  }

  private var tagTitle: some View {
    Label {
      Text("with").accessibilityIdentifier("post-media-tags")
    } icon: {
      Image(systemName: "person.crop.circle")
    }
  }

  private func taggedPeople(_ people: [MediaTaggedUser]) -> some View {
    ForEach(people) { person in
      Button {
        openRoute?.open(.user(.id(person.user)))
      } label: {
        Text("@" + person.username).fixedSize().minimumTapTarget()
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("post-media-tagged-" + person.user.userID)
    }
  }
}

struct PostStage<Content: View>: View {
  @ViewBuilder let content: () -> Content
  var body: some View { content() }
}

nonisolated extension PostRowModel {
  /// The single media-access decision used by every display, open, save, share, export,
  /// gallery and prefetch entry. A warning is masked until this browsing view reveals it.
  public func mediaAccess(settings: SensitiveMediaSettings? = nil, revealed: Bool = false)
    -> MediaAccess
  {
    restrictions?.mediaAccess(settings: settings, revealed: revealed)
      ?? MediaAccess(
        warning: mediaWarning, isRevealed: revealed, available: available,
        possiblySensitive: possiblySensitive, settings: settings)
  }
}

/// A post's displayed text with its script, as `PostRowModel.readingBody` keeps it.
nonisolated struct ReadingBody: Sendable, Equatable {
  let text: AttributedString
  let script: TextScript
  init(text: AttributedString, script: TextScript) {
    self.text = text
    self.script = script
  }
  /// A reply's text without the leading handle the "Replying to" line already shows.
  init(reading text: AttributedString, of post: PostRowModel) {
    let shown = Self.strippingReplyHandle(
      text, handle: post.replyTo == nil ? nil : post.replyHandle)
    self.init(text: shown, script: TextScript(shown))
  }
  static func strippingReplyHandle(_ text: AttributedString, handle: String?) -> AttributedString {
    guard let handle else { return text }
    let prefix = "@" + handle
    let characters = String(text.characters)
    guard characters.hasPrefix(prefix),
      characters.dropFirst(prefix.count).first?.isWhitespace == true
    else { return text }
    let count =
      prefix.count + characters.dropFirst(prefix.count).prefix(while: \.isWhitespace).count
    let start = text.characters.index(text.startIndex, offsetBy: count)
    return AttributedString(text[start...])
  }
}

/// Direction and script of a post's text, read once per row value instead of on each body pass.
nonisolated struct TextScript: Sendable, Equatable {
  /// The first strong letter reads right to left.
  let rightToLeft: Bool
  /// Han, kana or Hangul make up enough of the first letters to set the text more loosely.
  let cjk: Bool
  init(_ text: AttributedString) {
    rightToLeft = ParagraphDirection.firstStrong(in: text.unicodeScalars) == .rightToLeft
    cjk = ReadingLineHeight.isCJKDominant(String(text.characters.prefix(400)))
  }
}

/// A bound on how many lines a text can take, so a collapsible text that is clearly short skips
/// the hidden full-height copy that would only confirm it fits.
nonisolated enum TextLineBound {
  /// Whether `text` might wrap past `lines` lines in a column `width` wide at `size` points.
  /// Errs towards yes: no glyph is taken as narrower than an ASCII letter's full size, others
  /// as twice that, and wrapping at word boundaries may leave each line only half used.
  static func mayExceed(_ text: AttributedString, lines limit: Int, width: CGFloat, size: CGFloat)
    -> Bool
  {
    guard limit > 0, width > 0, size > 0 else { return true }
    // A full line holds at least this many size-wide units.
    let capacity = Double(width) / Double(size) / 2
    var lines = 0
    var units = 0.0
    func close() -> Bool {
      lines += max(1, Int((units / capacity).rounded(.up)))
      units = 0
      return lines > limit
    }
    for character in text.characters {
      if character.isNewline {
        if close() { return true }
        continue
      }
      units += weight(character)
      // A paragraph that alone fills more lines than allowed decides it.
      if units > capacity * Double(limit) { return true }
    }
    return close()
  }

  private static func weight(_ character: Character) -> Double {
    if character.isASCII { return 1 }
    // Ligatures such as U+FDFD set several letters wide in one glyph.
    if character.unicodeScalars.contains(where: { (0xFDF0...0xFDFF).contains($0.value) }) {
      return 8
    }
    return 2
  }
}
