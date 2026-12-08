import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity
public import RoostText

/// What the editor is completing right now. Only one token can end at the caret, so the two
/// kinds never compete; a mention keeps the local list first and a hashtag has no local list.
public enum ComposerCompletion: Sendable, Equatable {
  case mention(MentionQuery)
  case hashtag(HashtagQuery)

  public var context: TypeaheadContext {
    switch self {
    case .mention: .mention
    case .hashtag: .hashtag
    }
  }
  public var text: String {
    switch self {
    case .mention(let query): "@" + query.prefix
    case .hashtag(let query): query.prefix
    }
  }
}

/// One completion row: a person or a topic. Never a third kind.
public enum ComposerCandidate: Sendable, Equatable, Identifiable {
  case person(MentionCandidate)
  case topic(String)

  public var id: String {
    switch self {
    case .person(let candidate): "mention-" + candidate.id.userID
    case .topic(let topic): "topic-" + topic
    }
  }
  public var isPerson: Bool { if case .person = self { true } else { false } }
  public var personUsername: String? {
    if case .person(let candidate) = self { candidate.username } else { nil }
  }
  public var topicName: String? {
    if case .topic(let topic) = self { topic } else { nil }
  }
}

/// Debounced completion that keeps the local cache usable when the server read fails. Results
/// belong to one query, account session and token; a late answer never replaces a newer one.
@MainActor @Observable
public final class ComposerMentionsModel {
  public private(set) var candidates: [ComposerCandidate] = []
  public private(set) var query: MentionQuery?
  public private(set) var hashtag: HashtagQuery?
  /// True while the server answer for the current query is outstanding. The list already shows
  /// the local results, so the editor is never blocked.
  public private(set) var loadingRemote = false
  @ObservationIgnored private let source: (any MentionSuggesting)?
  @ObservationIgnored private let typeahead: (any TypeaheadSearching)?
  @ObservationIgnored private let owner: AccountRef
  @ObservationIgnored private let clock: any RequestClock
  @ObservationIgnored private var token = UUID()
  @ObservationIgnored private var completedQuery: ComposerCompletion?
  @ObservationIgnored private var work: Task<Void, Never>?
  @ObservationIgnored private var completion: ComposerCompletion?

  public init(
    source: (any MentionSuggesting)?, typeahead: (any TypeaheadSearching)? = nil,
    owner: AccountRef, clock: any RequestClock = MonotonicRequestClock()
  ) {
    self.source = source
    self.typeahead = typeahead
    self.owner = owner
    self.clock = clock
  }
  deinit { work?.cancel() }

  public func update(text: String, selection: TextOffsets, isComposing: Bool = false) {
    let next =
      ComposerText.mentionQuery(in: text, selection: selection, isComposing: isComposing)
      .map(ComposerCompletion.mention)
      ?? ComposerText.hashtagQuery(in: text, selection: selection, isComposing: isComposing)
      .map(ComposerCompletion.hashtag)
    if let completedQuery, next == completedQuery { return }
    completedQuery = nil
    guard completion != next else { return }
    // Typing on in the same mention or hashtag keeps the shown rows until the new answer
    // replaces them; another kind of token, or none, clears them.
    let continuing: Bool =
      switch (completion, next) {
      case (.mention, .mention?), (.hashtag, .hashtag?): true
      default: false
      }
    let shown = candidates
    cancel()
    if continuing { candidates = shown }
    completion = next
    query = { if case .mention(let value) = next { value } else { nil } }()
    hashtag = { if case .hashtag(let value) = next { value } else { nil } }()
    guard let next else { return }
    switch next {
    case .hashtag(let hashtag):
      // An empty `#` is not a query X answers; the editor waits for the first character.
      guard hashtag.prefix.utf16.count > 1 else { return }
    case .mention:
      break
    }
    let captured = token
    let owner = owner
    let clock = clock
    let local = source
    let remote = typeahead
    work = Task { @MainActor [weak self] in
      do {
        try await clock.sleep(for: .milliseconds(150))
        try Task.checkCancellation()
        var people: [MentionCandidate] = []
        if case .mention(let mention) = next, let local {
          people = (try? await local.mentionSuggestions(prefix: mention.prefix, owner: owner)) ?? []
        }
        guard let self, self.token == captured, self.completion == next, !Task.isCancelled
        else { return }
        self.candidates = people.map(ComposerCandidate.person)
        guard let remote else { return }
        self.loadingRemote = true
        defer { if self.token == captured { self.loadingRemote = false } }
        let results: TypeaheadResults
        do {
          results = try await remote.typeahead(
            context: next.context, text: next.text, owner: owner)
        } catch {
          // Completion is optional: a failed read leaves the local rows and the editor as it
          // was. A cancelled or replaced query must not install anything.
          return
        }
        guard self.token == captured, self.completion == next, !Task.isCancelled else { return }
        self.candidates = Self.merge(local: people, remote: results)
      } catch {
        // The debounce was cancelled or the answer was superseded.
      }
    }
  }

  /// Local people first, then the server's, never the same user ID twice. Topics follow.
  public static func merge(local: [MentionCandidate], remote: TypeaheadResults)
    -> [ComposerCandidate]
  {
    var rows = local.map(ComposerCandidate.person)
    var seen = Set(local.map(\.id.userID))
    for user in remote.users {
      guard seen.insert(user.id.userID).inserted, let candidate = user.mentionCandidate else {
        continue
      }
      rows.append(.person(candidate))
    }
    var topics: Set<String> = []
    for topic in remote.topics where topics.insert(topic.topic.lowercased()).inserted {
      rows.append(.topic(topic.topic))
    }
    return rows
  }

  public func cancel() {
    token = UUID()
    work?.cancel()
    work = nil
    candidates = []
    query = nil
    hashtag = nil
    completion = nil
    completedQuery = nil
    loadingRemote = false
  }

  /// A completed handle or topic before punctuation is still syntactically a query. Keep it
  /// dismissed until the person edits or moves the caret.
  public func completed(text: String, selection: TextOffsets) {
    cancel()
    completedQuery =
      ComposerText.mentionQuery(in: text, selection: selection).map(ComposerCompletion.mention)
      ?? ComposerText.hashtagQuery(in: text, selection: selection)
      .map(ComposerCompletion.hashtag)
  }
}

extension TypeaheadUser {
  /// The app's own mention entity, so a server person and a saved person are the same row kind.
  var mentionCandidate: MentionCandidate? {
    MentionCandidate(id: id, name: name, username: username)
  }
}
