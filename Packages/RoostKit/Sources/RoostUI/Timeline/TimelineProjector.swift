import Foundation
public import RoostDomain
import RoostIdentity
import RoostText

/// Limits invisible shell models to the rows they consume without changing full timeline pages.
nonisolated enum TimelineProjectionPurpose: Sendable, Equatable {
  case full
  case ownProfileHeader
  case stateOnly
}

public actor TimelineProjector {
  private struct CachedText: Sendable {
    let document: TextDocument
    let text: AttributedString
  }
  private struct FilterContentFingerprint: Equatable, Sendable {
    let text: AttributedString?
    let authorName: String?
    let authorHandle: String?
    let quoteAvailable: Bool
    let quoteText: AttributedString?
    let quoteAuthor: String?
  }
  private enum CachedFilterOutcome: Sendable, Equatable {
    case pass
    case hide
    case warn(FilterNotice)
  }
  private struct CachedFilterDecision: Sendable {
    let fingerprint: FilterContentFingerprint
    let outcome: CachedFilterOutcome
  }
  private struct LastProjection: Sendable {
    let binding: TimelineBinding
    let contentRevision: UInt64
    let filterRevision: UInt64
    let entryCount: Int
    let hasDuplicateEntryIDs: Bool
    let removedRepostsCount: Int
    let deletedPostsCount: Int
    let rows: [TimelineEntryRow]
  }
  private enum RowDependency: Sendable {
    case unaffected
    case affected
    case fallback
  }
  let purpose: TimelineProjectionPurpose
  private var textCache: LRUCache<PostIdentity, CachedText>
  private var cachedFilterRevision: UInt64?
  private var filterCache: LRUCache<PostIdentity, CachedFilterDecision>
  private var lastProjection: LastProjection?
  public init() {
    self.init(purpose: .full)
  }
  init(purpose: TimelineProjectionPurpose) {
    self.purpose = purpose
    let cacheCapacity = purpose == .full ? 512 : 0
    textCache = LRUCache(capacity: cacheCapacity)
    filterCache = LRUCache(capacity: cacheCapacity)
  }
  /// Rules that hide a post remove it (and an entry left without children); warning rules keep
  /// the post and name the rule. A post's own text and author are checked, then its quote's.
  public func project(_ snapshot: TimelineSnapshot, filters: FilterRuleSet = .empty) throws
    -> [TimelineEntryRow]
  {
    switch purpose {
    case .full:
      return try projectFull(snapshot, filters: filters)
    case .ownProfileHeader:
      return try projectOwnProfileHeader(snapshot)
    case .stateOnly:
      try Task.checkCancellation()
      return []
    }
  }
  private func projectFull(_ snapshot: TimelineSnapshot, filters: FilterRuleSet) throws
    -> [TimelineEntryRow]
  {
    if snapshot.contentRevision != 0,
      let last = lastProjection,
      last.binding == snapshot.binding,
      last.contentRevision == snapshot.contentRevision,
      last.filterRevision == filters.revision
    {
      return last.rows
    }
    if let incremental = try projectIncrementally(snapshot, filters: filters) {
      return incremental
    }
    if !filters.isEmpty, cachedFilterRevision != filters.revision {
      filterCache = LRUCache(capacity: 512)
      cachedFilterRevision = filters.revision
    }
    var rows: [TimelineEntryRow] = []
    rows.reserveCapacity(snapshot.state.entries.count)
    let positions = TimelineAppearanceIndex(entries: snapshot.state.entries)
    for entry in snapshot.state.entries {
      if let row = try projectEntry(
        entry, snapshot: snapshot, positions: positions, filters: filters)
      {
        rows.append(row)
      }
    }
    if snapshot.contentRevision != 0 {
      lastProjection = LastProjection(
        binding: snapshot.binding, contentRevision: snapshot.contentRevision,
        filterRevision: filters.revision, entryCount: snapshot.state.entries.count,
        hasDuplicateEntryIDs: positions.hasDuplicateEntryIDs,
        removedRepostsCount: snapshot.removedReposts.count,
        deletedPostsCount: snapshot.deletedPosts.count, rows: rows)
    } else {
      lastProjection = nil
    }
    return rows
  }
  private func projectOwnProfileHeader(_ snapshot: TimelineSnapshot) throws -> [TimelineEntryRow] {
    try Task.checkCancellation()
    let ownerAccount = snapshot.binding.account.id
    guard snapshot.binding.query.account == ownerAccount,
      snapshot.state.query.account == ownerAccount
    else {
      lastProjection = nil
      return []
    }
    if snapshot.contentRevision != 0,
      let last = lastProjection,
      last.binding == snapshot.binding,
      last.contentRevision == snapshot.contentRevision
    {
      return last.rows
    }
    let ownerUser = UserIdentity(provider: ownerAccount.provider, userID: ownerAccount.userID)
    var rows: [TimelineEntryRow] = []
    var includedRecommendedFollow = false
    for entry in snapshot.state.entries {
      try Task.checkCancellation()
      guard let matched = ownUserChild(in: entry, ownerUser: ownerUser) else { continue }
      if entry.purpose == .followRecommendation {
        if includedRecommendedFollow { continue }
        includedRecommendedFollow = true
      }
      recordProjectedEntry()
      let children = [
        TimelineChildRow(
          id: matched.childID,
          content: .user(
            user(matched.userID, records: snapshot.users, relationships: snapshot.relationships)))
      ]
      rows.append(
        TimelineEntryRow(
          id: entry.id, pinned: entry.pinned, children: children, occurrences: [],
          unread: snapshot.state.unreadEntries[entry.id.entryID], purpose: entry.purpose,
          moduleTitle: ListDirectoryModuleTitle.shown(
            entry.moduleTitle, query: snapshot.state.query),
          connectsPeople: entry.connectsPeople,
          preservesContext: isModule(entry),
          windowGaps: projectedGaps(
            snapshot.state.windowGaps[entry.id.entryID] ?? [], entry: entry, children: children)))
      if entry.purpose != .followRecommendation {
        break
      }
    }
    if snapshot.contentRevision != 0 {
      lastProjection = LastProjection(
        binding: snapshot.binding, contentRevision: snapshot.contentRevision,
        filterRevision: 0, entryCount: snapshot.state.entries.count,
        hasDuplicateEntryIDs: false,
        removedRepostsCount: snapshot.removedReposts.count,
        deletedPostsCount: snapshot.deletedPosts.count, rows: rows)
    } else {
      lastProjection = nil
    }
    return rows
  }
  private func ownUserChild(in entry: TimelineEntry, ownerUser: UserIdentity)
    -> (childID: String, userID: UserIdentity)?
  {
    switch entry.content {
    case .item(let item):
      guard case .user(let id) = item, id == ownerUser else { return nil }
      return (entry.id.entryID, id)
    case .module(let items):
      for item in items {
        if case .user(let id) = item.content, id == ownerUser {
          return (item.id, id)
        }
      }
      return nil
    }
  }
  private func projectIncrementally(
    _ snapshot: TimelineSnapshot, filters: FilterRuleSet
  ) throws -> [TimelineEntryRow]? {
    guard snapshot.contentRevision != 0,
      let delta = snapshot.postInteractionDelta,
      delta.previousContentRevision != 0,
      delta.previousContentRevision != snapshot.contentRevision,
      let last = lastProjection,
      last.binding == snapshot.binding,
      last.contentRevision == delta.previousContentRevision,
      last.filterRevision == filters.revision,
      filters.isEmpty || cachedFilterRevision == filters.revision,
      !last.hasDuplicateEntryIDs,
      last.entryCount == snapshot.state.entries.count,
      last.removedRepostsCount == snapshot.removedReposts.count,
      last.deletedPostsCount == snapshot.deletedPosts.count,
      !snapshot.deletedPosts.contains(delta.post),
      snapshot.posts[delta.post] != nil
    else { return nil }

    let entries = snapshot.state.entries
    var affected: [(rowIndex: Int, entry: TimelineEntry)] = []
    var entryIndex = 0
    for (rowIndex, row) in last.rows.enumerated() {
      while entryIndex < entries.count, entries[entryIndex].id != row.id {
        entryIndex += 1
      }
      guard entryIndex < entries.count else { return nil }
      let entry = entries[entryIndex]
      entryIndex += 1
      switch rowDependency(row, on: delta.post) {
      case .unaffected:
        break
      case .affected:
        guard isModule(entry) == row.preservesContext else { return nil }
        affected.append((rowIndex, entry))
      case .fallback:
        return nil
      }
    }

    var rows = last.rows
    if !affected.isEmpty {
      let positions = TimelineAppearanceIndex(entries: affected.map { $0.entry })
      for item in affected {
        guard
          let rebuilt = try projectEntry(
            item.entry, snapshot: snapshot, positions: positions, filters: filters)
        else {
          return nil
        }
        rows[item.rowIndex] = rebuilt
      }
    }
    lastProjection = LastProjection(
      binding: snapshot.binding, contentRevision: snapshot.contentRevision,
      filterRevision: filters.revision, entryCount: entries.count, hasDuplicateEntryIDs: false,
      removedRepostsCount: snapshot.removedReposts.count,
      deletedPostsCount: snapshot.deletedPosts.count, rows: rows)
    return rows
  }
  private func projectEntry(
    _ entry: TimelineEntry, snapshot: TimelineSnapshot, positions: TimelineAppearanceIndex,
    filters: FilterRuleSet
  ) throws -> TimelineEntryRow? {
    recordProjectedEntry()
    try Task.checkCancellation()
    var children: [TimelineChildRow]
    switch entry.content {
    case .item(let item):
      if ignoredContent(item, query: snapshot.state.query)
        || removedRepost(item, snapshot: snapshot)
      {
        return nil
      }
      if snapshot.state.query.timeline == .home, hiddenOnHome(item, snapshot: snapshot) {
        return nil
      }
      children = [
        TimelineChildRow(
          id: entry.id.entryID,
          content: row(item, entry: entry, child: nil, snapshot: snapshot, positions: positions))
      ]
    case .module(let items):
      children = []
      children.reserveCapacity(items.count)
      for item in items {
        guard !ignoredContent(item.content, query: snapshot.state.query),
          !removedRepost(item.content, snapshot: snapshot),
          snapshot.state.query.timeline != .home
            || !hiddenOnHome(item.content, snapshot: snapshot)
        else { continue }
        children.append(
          TimelineChildRow(
            id: item.id,
            content: row(
              item.content, entry: entry, child: item.id, snapshot: snapshot, positions: positions
            )))
      }
      if !items.isEmpty, children.isEmpty { return nil }
    }
    if !filters.isEmpty {
      let before = children.count
      children = children.compactMap { filter($0, rules: filters) }
      if before > 0, children.isEmpty { return nil }
    }
    let visible = visibleOccurrences(for: entry, children: children)
    return TimelineEntryRow(
      id: entry.id, pinned: entry.pinned, children: children, occurrences: visible,
      unread: snapshot.state.unreadEntries[entry.id.entryID], purpose: entry.purpose,
      moduleTitle: ListDirectoryModuleTitle.shown(
        entry.moduleTitle, query: snapshot.state.query),
      connectsPeople: entry.connectsPeople,
      preservesContext: isModule(entry),
      windowGaps: projectedGaps(
        snapshot.state.windowGaps[entry.id.entryID] ?? [], entry: entry, children: children))
  }
  private func isModule(_ entry: TimelineEntry) -> Bool {
    if case .module = entry.content { return true }
    return false
  }
  private func rowDependency(_ row: TimelineEntryRow, on target: PostIdentity) -> RowDependency {
    var affected = false
    for child in row.children {
      switch child.content {
      case .post(let post):
        if post.restrictions?.chain.count ?? 0 >= 32
          || post.quote?.restrictions?.chain.count ?? 0 >= 32
        {
          return .fallback
        }
        if postMatches(post, target: target) {
          affected = true
        }
      case .notification:
        return .fallback
      case .user, .list, .community, .topic, .gap, .label, .trend, .tile, .unavailable:
        break
      }
    }
    return affected ? .affected : .unaffected
  }
  private func postMatches(_ post: PostRowModel, target: PostIdentity) -> Bool {
    if post.id == target || restrictionsMatch(post.restrictions, target: target) {
      return true
    }
    if let quote = post.quote {
      if quote.id == target || restrictionsMatch(quote.restrictions, target: target) {
        return true
      }
    }
    return false
  }
  private func restrictionsMatch(
    _ restrictions: EffectivePostRestrictions?, target: PostIdentity
  ) -> Bool {
    guard let restrictions else { return false }
    if restrictions.appearance.post == target
      || restrictions.appearance.original == target
      || restrictions.appearance.ancestors.contains(target)
    {
      return true
    }
    return restrictions.chain.contains { $0.post.id == target }
  }
  private func visibleOccurrences(for entry: TimelineEntry, children: [TimelineChildRow])
    -> [OccurrenceIdentity]
  {
    switch children.count {
    case 0:
      return []
    case 1:
      let only = children[0]
      guard case .post(let post) = only.content, post.available else { return [] }
      switch entry.content {
      case .item(let item):
        guard only.id == entry.id.entryID,
          case .post(let reference, let repost) = item,
          let postID = (repost?.original ?? reference).identity
        else { return [] }
        return [
          OccurrenceIdentity(
            entry: entry.id, post: postID, sortIndex: entry.sortIndex, childID: nil)
        ]
      case .module(let items):
        var result: [OccurrenceIdentity] = []
        for item in items where item.id == only.id {
          guard case .post(let reference, let repost) = item.content,
            let postID = (repost?.original ?? reference).identity
          else { continue }
          result.append(
            OccurrenceIdentity(
              entry: entry.id, post: postID, sortIndex: entry.sortIndex, childID: item.id))
        }
        return result
      }
    default:
      var availablePostChildIDs: Set<String> = []
      availablePostChildIDs.reserveCapacity(children.count)
      for child in children {
        if case .post(let post) = child.content, post.available {
          availablePostChildIDs.insert(child.id)
        }
      }
      guard !availablePostChildIDs.isEmpty else { return [] }
      switch entry.content {
      case .item(let item):
        guard availablePostChildIDs.contains(entry.id.entryID),
          case .post(let reference, let repost) = item,
          let postID = (repost?.original ?? reference).identity
        else { return [] }
        return [
          OccurrenceIdentity(
            entry: entry.id, post: postID, sortIndex: entry.sortIndex, childID: nil)
        ]
      case .module(let items):
        var result: [OccurrenceIdentity] = []
        result.reserveCapacity(availablePostChildIDs.count)
        for item in items where availablePostChildIDs.contains(item.id) {
          guard case .post(let reference, let repost) = item.content,
            let postID = (repost?.original ?? reference).identity
          else { continue }
          result.append(
            OccurrenceIdentity(
              entry: entry.id, post: postID, sortIndex: entry.sortIndex, childID: item.id))
        }
        return result
      }
    }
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
      // A prompt asks about X's own app or ranking ("Are these results relevant?").
      if ["TimelineMessagePrompt", "TimelinePrompt", "TimelineFrame"].contains(type) {
        return true
      }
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
  private func filter(_ child: TimelineChildRow, rules: FilterRuleSet) -> TimelineChildRow? {
    guard case .post(var post) = child.content, post.available else { return child }
    let fingerprint = FilterContentFingerprint(
      text: post.text,
      authorName: post.author?.name,
      authorHandle: post.author?.username,
      quoteAvailable: post.quote?.available == true,
      quoteText: post.quote?.available == true ? post.quote?.text : nil,
      quoteAuthor: post.quote?.available == true ? post.quote?.author : nil)
    let outcome: CachedFilterOutcome
    if let id = post.id, let cached = filterCache.value(for: id), cached.fingerprint == fingerprint
    {
      outcome = cached.outcome
    } else {
      recordFilterRuleMatchWork()
      outcome = Self.filterOutcome(for: post, rules: rules)
      if let id = post.id {
        filterCache.insert(
          CachedFilterDecision(fingerprint: fingerprint, outcome: outcome), for: id)
      }
    }
    switch outcome {
    case .pass: return child
    case .hide: return nil
    case .warn(let notice):
      post.filtered = notice
      return TimelineChildRow(id: child.id, content: .post(post))
    }
  }
  nonisolated static func filter(_ child: TimelineChildRow, rules: FilterRuleSet)
    -> TimelineChildRow?
  {
    guard case .post(var post) = child.content, post.available else { return child }
    switch filterOutcome(for: post, rules: rules) {
    case .pass: return child
    case .hide: return nil
    case .warn(let notice):
      post.filtered = notice
      return TimelineChildRow(id: child.id, content: .post(post))
    }
  }
  private nonisolated static func filterOutcome(for post: PostRowModel, rules: FilterRuleSet)
    -> CachedFilterOutcome
  {
    guard let match = subjects(post).lazy.compactMap({ rules.decision($0) }).first else {
      return .pass
    }
    switch match.rule.action {
    case .hide: return .hide
    case .warn:
      return .warn(
        FilterNotice(
          rule: match.rule.id, source: match.rule.source.id, summary: match.rule.expression.source))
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
    case .plain, .note:
      guard let text = textDocument(for: projection.post) else { return nil }
      document = text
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
  /// The text as rows render it, its card, Article and quote links marked as their attachments.
  private func textDocument(for post: PostRecord) -> TextDocument? {
    switch post.content {
    case .plain(let text), .note(let text): PostAttachmentLinks.document(text, post: post)
    default: nil
    }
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
        authorVerified: quoted.post.author.flatMap { user($0, records: snapshot.users).verified },
        media: quoted.post.media ?? [],
        translatable: quoted.post.translatable,
        translation: quoted.post.translation,
        textDocument: textDocument(for: quoted.post),
        language: quoted.post.language)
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
      language: value.language,
      textDocument: textDocument(for: value),
      card: value.card, replyTo: value.replyTo,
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
