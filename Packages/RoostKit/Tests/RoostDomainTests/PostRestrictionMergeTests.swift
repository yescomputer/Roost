import Foundation
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

@testable import RoostDomain

struct PostRestrictionMergeTests {
  let account = AccountID(userID: "SYNTHETIC-owner")
  let post = PostIdentity(postID: "SYNTHETIC-post")
  let conversation = PostIdentity(postID: "SYNTHETIC-conversation")
  func media(_ allowed: Bool?, complete: Bool = false) -> Media {
    Media(
      id: .remote("SYNTHETIC-media"), kind: .video,
      previewURL: URL(string: "https://example.invalid/preview.jpg"), alt: nil, width: nil,
      height: nil,
      durationMilliseconds: nil, variants: [], allowDownload: allowed,
      downloadPermissionIsComplete: complete)
  }
  func delta(
    sensitive: FieldInput<Bool> = .missing, allowed: Bool? = nil,
    muted: FieldInput<Bool> = .missing, complete: Bool = false
  ) -> EntityDelta {
    var p = PostPatch(id: post)
    p.author = .value(UserIdentity(userID: "SYNTHETIC-author"))
    p.content = .value(
      .plain(TextDocument(rawText: "SYNTHETIC", textRevision: "1", indexUnit: .unicodeScalar)))
    p.conversation = .value(conversation)
    p.possiblySensitive = sensitive
    p.sensitiveReadComplete = complete
    p.media = .value([media(allowed, complete: complete)])
    var v = PostViewerPatch(account: account, post: post, fields: [:])
    v.conversationMuted = muted
    v.visibility = .value(.visible)
    var result = EntityDelta()
    result.posts = [p]
    result.postViewers = [v]
    return result
  }
  @Test(arguments: [false, true]) func sameResponseRestrictionUnionIgnoresOccurrenceOrder(
    _ reversed: Bool
  ) throws {
    let a = delta(sensitive: .value(true), allowed: false, muted: .value(true))
    let b = delta(sensitive: .value(false), allowed: true, muted: .value(false), complete: true)
    var combined = EntityDelta()
    combined.posts = reversed ? b.posts + a.posts : a.posts + b.posts
    combined.postViewers = reversed ? b.postViewers + a.postViewers : a.postViewers + b.postViewers
    var store = EntityStore()
    try store.apply(combined, account: account, order: 1)
    let value = try #require(store.posts(account: account)[post])
    #expect(value.post.possiblySensitive == true)
    #expect(value.post.media?.first?.allowDownload == false)
    #expect(value.viewer.conversationMuted == true)
  }
  @Test(arguments: [FieldInput<Bool>.missing, .null, .value(false)])
  func partialReadsCannotEraseKnownRestrictionAndColdReplayKeepsIt(_ value: FieldInput<Bool>) throws
  {
    var store = EntityStore()
    try store.apply(
      delta(sensitive: .value(true), allowed: false, muted: .value(true)), account: account,
      order: 1)
    try store.apply(delta(sensitive: value, allowed: nil), account: account, order: 2)
    let first = try #require(store.posts(account: account)[post])
    #expect(first.post.possiblySensitive == true && first.post.media?.first?.allowDownload == false)
    #expect(first.viewer.conversationMuted == true)
    let owner = AccountRef(id: account, sessionGeneration: 1)
    let query = QueryIdentity(account: account, timeline: .post, owner: post.postID)
    let binding = TimelineBinding(slotID: UUID(), identity: UUID(), query: query, account: owner)
    var state = TimelineState(query: query)
    state.entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "SYNTHETIC-entry"), sortIndex: "1",
        content: .item(.post(.present(post), repost: nil)))
    ]
    let archive = TimelineArchive(
      snapshot: TimelineSnapshot(binding: binding, state: state, posts: [post: first], users: [:]))
    let bytes = try JSONEncoder().encode(archive)
    let cold = try JSONDecoder().decode(TimelineArchive.self, from: bytes)
    var reopened = EntityStore()
    try reopened.apply(cold.entityDelta, account: account, order: 0)
    let restored = try #require(reopened.posts(account: account)[post])
    #expect(
      restored.post.possiblySensitive == true && restored.post.media?.first?.allowDownload == false)
    #expect(restored.viewer.conversationMuted == true)
    try reopened.apply(
      delta(sensitive: .value(false), allowed: true, muted: .value(false), complete: true),
      account: account, order: 3)
    #expect(reopened.posts(account: account)[post]?.post.possiblySensitive == false)
    #expect(reopened.posts(account: account)[post]?.post.media?.first?.allowDownload == true)
    #expect(reopened.posts(account: account)[post]?.viewer.conversationMuted == false)
  }
  @Test func serverConversationFlagPropagatesOnlyToItsConversationAndAccountAndHonorsOrder() throws
  {
    var initial = delta()
    for name in ["SYNTHETIC-reply1", "SYNTHETIC-reply2", "SYNTHETIC-other"] {
      var p = PostPatch(id: PostIdentity(postID: name))
      p.conversation = .value(name == "SYNTHETIC-other" ? PostIdentity(postID: name) : conversation)
      initial.posts.append(p)
    }
    var store = EntityStore()
    try store.apply(initial, account: account, order: 1)
    try store.apply(delta(muted: .value(true)), account: account, order: 4)
    try store.apply(delta(muted: .value(false)), account: account, order: 2)
    for id in [
      post, PostIdentity(postID: "SYNTHETIC-reply1"), PostIdentity(postID: "SYNTHETIC-reply2"),
    ] {
      #expect(store.posts(account: account)[id]?.viewer.conversationMuted == true)
    }
    #expect(
      store.posts(account: account)[PostIdentity(postID: "SYNTHETIC-other")]?.viewer
        .conversationMuted == nil)
    #expect(store.posts(account: AccountID(userID: "SYNTHETIC-other-owner")).isEmpty)
  }
  @Test(arguments: Array(0..<16))
  func centralMediaAccessKeepsWarningShowAndAvailabilityPriority(_ bits: Int) {
    let sensitive = bits & 1 != 0
    let wrapper = bits & 2 != 0
    let reveal = bits & 4 != 0
    let available = bits & 8 != 0
    let settings: [SensitiveMediaSettings?] = [
      nil,
      .init(
        displaySensitiveMedia: true, canAllow: false, adult: .warn, other: .warn, violent: .warn),
      .init(displaySensitiveMedia: true, canAllow: true, adult: nil, other: .warn, violent: .warn),
      .init(
        displaySensitiveMedia: false, canAllow: true, adult: .warn, other: .warn, violent: .warn),
      .init(
        displaySensitiveMedia: true, canAllow: true, adult: .hide, other: .warn, violent: .warn),
      .init(
        displaySensitiveMedia: true, canAllow: true, adult: .warn, other: .warn, violent: .warn),
    ]
    for (index, setting) in settings.enumerated() {
      let masked = wrapper || (sensitive && index != settings.count - 1)
      let access = MediaAccess(
        warning: wrapper ? .init(title: "SYNTHETIC", text: nil) : nil,
        isRevealed: reveal, available: available, possiblySensitive: sensitive, settings: setting)
      #expect(access.isAllowed == (available && (!masked || reveal)))
      #expect(access.canExport == (available && !masked))
      #expect(access.canDownload(media(true)) == (available && !masked))
      #expect(access.canDownload(media(false)) == (available && !masked))
      #expect(access.canDownload(media(nil)) == (available && !masked))
    }
  }
}

extension PostRestrictionMergeTests {
  @Test(arguments: [false, true], [false, true])
  func downloadPermissionUsesHTTPOrderAndMissingDoesNotAdvanceIt(
    _ article: Bool, _ original: Bool
  ) throws {
    let owner = AccountRef(id: account, sessionGeneration: 1)
    let clock = RequestObservationClock()
    let old = try clock.begin(owner)
    let newer = try clock.begin(owner)
    let delayed = try clock.begin(owner)
    let missing = try clock.begin(owner)
    func input(_ allowed: Bool?) -> EntityDelta {
      var value = delta(allowed: allowed, complete: true)
      if article {
        value.posts[0].media = .missing
        value.posts[0].articlePreview = .value(
          ArticlePreview(
            id: "SYNTHETIC-article", title: nil, preview: nil,
            body: ArticleBody(blocks: [], cover: media(allowed, complete: true))))
      }
      return value
    }
    var store = EntityStore()
    func permission() -> Bool? {
      let record = store.posts(account: account)[post]?.post
      return article
        ? record?.articlePreview?.body?.cover?.allowDownload : record?.media?.first?.allowDownload
    }
    store.commit(
      try store.prepare(input(original), account: account, order: 1, muteObservation: old))
    store.commit(
      try store.prepare(input(!original), account: account, order: 2, muteObservation: newer))
    store.commit(
      try store.prepare(input(nil), account: account, order: 3, muteObservation: missing))
    store.commit(
      try store.prepare(input(original), account: account, order: 4, muteObservation: old))
    #expect(permission() == !original)
    // The delayed HTTP request is newer than the installed value, but older than the
    // missing-field response and its consumer. Only its explicit permission advances authority.
    store.commit(
      try store.prepare(input(original), account: account, order: 2, muteObservation: delayed))
    #expect(permission() == original)
  }

  @Test(arguments: [false, true])
  func sameResponseConversationConflictIsIndependentOfRootReplyOrder(_ reversed: Bool) throws {
    var d = delta(muted: .value(true))
    let reply = PostIdentity(postID: "SYNTHETIC-reply")
    var p = PostPatch(id: reply)
    p.conversation = .value(conversation)
    var v = PostViewerPatch(account: account, post: reply, fields: [:])
    v.conversationMuted = .value(false)
    if reversed {
      d.posts.insert(p, at: 0)
      d.postViewers.insert(v, at: 0)
    } else {
      d.posts.append(p)
      d.postViewers.append(v)
    }
    var store = EntityStore()
    try store.apply(d, account: account, order: 1)
    #expect(store.posts(account: account)[post]?.viewer.conversationMuted == true)
    #expect(store.posts(account: account)[reply]?.viewer.conversationMuted == true)
  }
}

extension PostRestrictionMergeTests {
  @Test func replayingAnOlderCachedAllowCannotLiftAProhibitionButANewCompleteReadCan() async throws
  {
    let owner = AccountRef(id: account, sessionGeneration: 1)
    func archive(_ allowed: Bool, query: QueryIdentity) throws -> TimelineArchive {
      var entities = EntityStore()
      try entities.apply(delta(allowed: allowed, complete: true), account: account, order: 1)
      let binding = TimelineBinding(slotID: UUID(), identity: UUID(), query: query, account: owner)
      var state = TimelineState(query: query)
      state.entries = [
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "SYNTHETIC-entry"), sortIndex: "1",
          content: .item(.post(.present(post), repost: nil)))
      ]
      return TimelineArchive(
        snapshot: TimelineSnapshot(
          binding: binding, state: state, posts: entities.posts(account: account), users: [:]))
    }
    let home = QueryIdentity(account: account, timeline: .home)
    let bookmarks = QueryIdentity(account: account, timeline: .bookmarks)
    let denied = try archive(false, query: home)
    let oldAllowed = try archive(true, query: bookmarks)
    let cold = TimelineStore()
    let a = try await cold.bind(slotID: UUID(), query: home, account: owner)
    try await cold.replay(denied, ticket: cold.beginReplay(a))
    let b = try await cold.bind(slotID: UUID(), query: bookmarks, account: owner)
    try await cold.replay(oldAllowed, ticket: cold.beginReplay(b))
    #expect(try await cold.snapshot(b).posts[post]?.post.media?.first?.allowDownload == false)
    let ticket = try await cold.begin(.refresh, binding: b)
    try await cold.commit(
      NormalizedBatch(
        entities: delta(allowed: true, complete: true),
        patch: TimelinePatch(
          query: bookmarks,
          direction: .refresh, instructions: [.add(oldAllowed.entries)]), issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    #expect(try await cold.snapshot(a).posts[post]?.post.media?.first?.allowDownload == true)
  }
}

extension PostRestrictionMergeTests {
  @Test func sameMuteReadStillPublishesNewAuthority() throws {
    var store = EntityStore()
    var initial = delta(muted: .value(false))
    let reply = PostIdentity(postID: "SYNTHETIC-reply")
    var member = PostPatch(id: reply)
    member.conversation = .value(conversation)
    initial.posts.append(member)
    try store.apply(initial, account: account, order: 1)
    let before = try #require(store.projection(account: account, id: reply))
    let committed = try store.apply(delta(muted: .value(false)), account: account, order: 2)
    let after = try #require(store.projection(account: account, id: reply))
    #expect(after.viewer.conversationMuted == false)
    #expect(after.viewer.revision > before.viewer.revision)
    #expect(committed.changedPosts.contains(post) && committed.changedPosts.contains(reply))
    #expect(after.conversationMuteReadVersion != before.conversationMuteReadVersion)
  }

  private func memberPatch(_ id: PostIdentity, conversation: FieldInput<PostIdentity>) -> PostPatch
  {
    var patch = PostPatch(id: id)
    patch.conversation = conversation
    return patch
  }

  private func viewerPatch(
    _ id: PostIdentity, account: AccountID? = nil, muted: FieldInput<Bool>?
  ) -> PostViewerPatch {
    var patch = PostViewerPatch(account: account ?? self.account, post: id, fields: [:])
    patch.conversationMuted = muted
    return patch
  }

  @Test(arguments: [false, true])
  func sameBatchConversationMutePrefersTrueAndRespectsAbsentNullAndAccountIsolation(
    _ trueLast: Bool
  ) throws {
    let otherAccount = AccountID(userID: "SYNTHETIC-other-owner")
    let otherConversation = PostIdentity(postID: "SYNTHETIC-other-conversation")
    let committedSibling = PostIdentity(postID: "SYNTHETIC-committed-sibling")
    let stagedOnly = PostIdentity(postID: "SYNTHETIC-staged-only")
    let unrelated = PostIdentity(postID: "SYNTHETIC-unrelated")
    var store = EntityStore()
    var seed = EntityDelta()
    seed.posts = [
      memberPatch(committedSibling, conversation: .value(conversation)),
      memberPatch(unrelated, conversation: .value(otherConversation)),
    ]
    try store.apply(seed, account: account, order: 1)
    var otherSeed = EntityDelta()
    otherSeed.posts = [memberPatch(committedSibling, conversation: .value(conversation))]
    try store.apply(otherSeed, account: otherAccount, order: 1)

    let batchMembers = (0..<12).map { PostIdentity(postID: "SYNTHETIC-member-\($0)") }
    let trueMember = PostIdentity(postID: "SYNTHETIC-true-member")
    var batch = EntityDelta()
    var orderedPosts = batchMembers.map { memberPatch($0, conversation: .value(conversation)) }
    var orderedViewers: [PostViewerPatch] = batchMembers.enumerated().map { index, id in
      let muted: FieldInput<Bool> =
        switch index {
        case 0: .missing
        case 1: .null
        default: .value(false)
        }
      return viewerPatch(id, muted: muted)
    }
    if trueLast {
      orderedPosts.append(memberPatch(trueMember, conversation: .value(conversation)))
      orderedViewers.append(viewerPatch(trueMember, muted: .value(true)))
    } else {
      orderedPosts.insert(memberPatch(trueMember, conversation: .value(conversation)), at: 0)
      orderedViewers.insert(viewerPatch(trueMember, muted: .value(true)), at: 0)
    }
    orderedPosts.append(memberPatch(stagedOnly, conversation: .value(conversation)))
    batch.posts = orderedPosts
    batch.postViewers = orderedViewers

    let applied = try store.apply(batch, account: account, order: 2)
    let allMembers = batchMembers + [trueMember, committedSibling, stagedOnly]
    for id in allMembers {
      #expect(store.projection(account: account, id: id)?.viewer.conversationMuted == true)
      #expect(applied.changedPosts.contains(id))
    }
    #expect(store.projection(account: account, id: unrelated)?.viewer.conversationMuted == nil)
    #expect(!applied.changedPosts.contains(unrelated))
    #expect(
      store.projection(account: otherAccount, id: committedSibling)?.viewer.conversationMuted == nil
    )

    let versionBeforeAbsent = store.projection(account: account, id: committedSibling)?
      .conversationMuteReadVersion
    var absentOnly = EntityDelta()
    absentOnly.postViewers = [
      viewerPatch(batchMembers[0], muted: .missing),
      viewerPatch(batchMembers[1], muted: .null),
      viewerPatch(batchMembers[2], muted: nil),
    ]
    let preparedAbsent = try store.prepare(absentOnly, account: account, order: 3)
    store.commit(preparedAbsent)
    #expect(preparedAbsent.changedPosts.isEmpty)
    #expect(preparedAbsent.stagedEntityCount == 3)
    #expect(
      store.projection(account: account, id: committedSibling)?.viewer.conversationMuted == true)
    #expect(
      store.projection(account: account, id: committedSibling)?.conversationMuteReadVersion
        == versionBeforeAbsent)

    var unmute = EntityDelta()
    unmute.postViewers = [
      viewerPatch(batchMembers[0], muted: .missing),
      viewerPatch(batchMembers[1], muted: .null),
      viewerPatch(batchMembers[2], muted: .value(false)),
    ]
    _ = try store.apply(unmute, account: account, order: 4)
    for id in allMembers {
      #expect(store.projection(account: account, id: id)?.viewer.conversationMuted == false)
    }
  }

  @Test func sameBatchConversationMuteTracksJoiningLeavingAndMovingMembers() throws {
    let otherConversation = PostIdentity(postID: "SYNTHETIC-conversation-2")
    let c1Source = PostIdentity(postID: "SYNTHETIC-c1-source")
    let staying = PostIdentity(postID: "SYNTHETIC-staying")
    let movingToC2 = PostIdentity(postID: "SYNTHETIC-moving")
    let leavingToNull = PostIdentity(postID: "SYNTHETIC-leaving")
    let joiningC1 = PostIdentity(postID: "SYNTHETIC-joining")
    let c2Source = PostIdentity(postID: "SYNTHETIC-c2-source")
    let c2Sibling = PostIdentity(postID: "SYNTHETIC-c2-sibling")

    var store = EntityStore()
    var initial = EntityDelta()
    initial.posts = [
      memberPatch(c1Source, conversation: .value(conversation)),
      memberPatch(staying, conversation: .value(conversation)),
      memberPatch(movingToC2, conversation: .value(conversation)),
      memberPatch(leavingToNull, conversation: .value(conversation)),
      memberPatch(c2Source, conversation: .value(otherConversation)),
      memberPatch(c2Sibling, conversation: .value(otherConversation)),
    ]
    try store.apply(initial, account: account, order: 1)

    var update = EntityDelta()
    update.posts = [
      memberPatch(movingToC2, conversation: .value(otherConversation)),
      memberPatch(leavingToNull, conversation: .null),
      memberPatch(joiningC1, conversation: .value(conversation)),
    ]
    update.postViewers = [
      viewerPatch(c1Source, muted: .value(true)),
      viewerPatch(c2Source, muted: .value(false)),
    ]
    try store.apply(update, account: account, order: 2)

    for id in [c1Source, staying, joiningC1] {
      #expect(store.projection(account: account, id: id)?.viewer.conversationMuted == true)
    }
    for id in [c2Source, c2Sibling, movingToC2] {
      #expect(store.projection(account: account, id: id)?.viewer.conversationMuted == false)
    }
    #expect(store.projection(account: account, id: leavingToNull)?.viewer.conversationMuted == nil)
  }

  @Test func conversationMutePropagationHonorsObservationOrderingAndWriteProtection() throws {
    let sibling = PostIdentity(postID: "SYNTHETIC-sibling")
    var store = EntityStore()
    var initial = EntityDelta()
    initial.posts = [
      memberPatch(post, conversation: .value(conversation)),
      memberPatch(sibling, conversation: .value(conversation)),
    ]
    try store.apply(initial, account: account, order: 1)

    let owner1 = AccountRef(id: account, sessionGeneration: 1)
    let owner2 = AccountRef(id: account, sessionGeneration: 2)
    let clock = RequestObservationClock()
    let obs1 = try clock.begin(owner1)
    let obs2 = try clock.begin(owner1)
    let obs3 = try clock.begin(owner1)
    let otherClockObs = try RequestObservationClock().begin(owner1)
    let nextSessionObs = try RequestObservationClock().begin(owner2)

    func muteDelta(_ muted: Bool) -> EntityDelta {
      var result = EntityDelta()
      result.postViewers = [viewerPatch(post, muted: .value(muted))]
      return result
    }

    try store.apply(muteDelta(true), account: account, order: 2, observation: obs2)
    let expectedObs2 = PostProjectionVersion(store: obs2.clock, revision: obs2.sequence)
    for id in [post, sibling] {
      let projection = try #require(store.projection(account: account, id: id))
      #expect(projection.viewer.conversationMuted == true)
      #expect(projection.conversationMuteReadVersion == expectedObs2)
    }

    let rejectedObservations: [RequestObservation?] = [obs1, obs2, otherClockObs, nil]
    for (index, rejected) in rejectedObservations.enumerated() {
      let prepared = try store.prepare(
        muteDelta(false), account: account, order: UInt64(3 + index), muteObservation: rejected)
      store.commit(prepared)
      #expect(prepared.changedPosts.isEmpty)
      #expect(prepared.stagedEntityCount == 1)
      for id in [post, sibling] {
        let projection = try #require(store.projection(account: account, id: id))
        #expect(projection.viewer.conversationMuted == true)
        #expect(projection.conversationMuteReadVersion == expectedObs2)
      }
    }

    let newer = try store.apply(muteDelta(false), account: account, order: 2, observation: obs3)
    #expect(newer.changedPosts == [post, sibling])
    let expectedObs3 = PostProjectionVersion(store: obs3.clock, revision: obs3.sequence)
    for id in [post, sibling] {
      let projection = try #require(store.projection(account: account, id: id))
      #expect(projection.viewer.conversationMuted == false)
      #expect(projection.conversationMuteReadVersion == expectedObs3)
    }

    _ = try store.apply(muteDelta(true), account: account, order: 1, observation: nextSessionObs)
    let expectedNext = PostProjectionVersion(
      store: nextSessionObs.clock, revision: nextSessionObs.sequence)
    for id in [post, sibling] {
      let projection = try #require(store.projection(account: account, id: id))
      #expect(projection.viewer.conversationMuted == true)
      #expect(projection.conversationMuteReadVersion == expectedNext)
    }
  }

  @Test func conversationMutePreparationStagesAtomicallyAndRollsBackOnError() throws {
    let sibling = PostIdentity(postID: "SYNTHETIC-sibling")
    var initial = EntityDelta()
    initial.posts = [
      memberPatch(post, conversation: .value(conversation)),
      memberPatch(sibling, conversation: .value(conversation)),
    ]
    var mute = EntityDelta()
    mute.postViewers = [viewerPatch(post, muted: .value(true))]

    var store = EntityStore()
    try store.apply(initial, account: account, order: 1)
    let prepared = try store.prepare(mute, account: account, order: 2)
    #expect(prepared.changedPosts == [post, sibling])
    #expect(store.projection(account: account, id: post)?.viewer.conversationMuted == nil)
    #expect(store.projection(account: account, id: sibling)?.viewer.conversationMuted == nil)

    var wrongAccountDelta = EntityDelta()
    wrongAccountDelta.postViewers = [
      viewerPatch(post, account: AccountID(userID: "SYNTHETIC-other-owner"), muted: .value(true))
    ]
    #expect(throws: EntityStoreError.wrongAccount) {
      _ = try store.prepare(wrongAccountDelta, account: account, order: 2)
    }
    store.commit(prepared)
    #expect(store.projection(account: account, id: post)?.viewer.conversationMuted == true)
    #expect(store.projection(account: account, id: sibling)?.viewer.conversationMuted == true)

    var limited = EntityStore(revision: UInt64.max - 3)
    try limited.apply(initial, account: account, order: 1)
    #expect(limited.currentRevision == UInt64.max - 1)
    #expect(throws: EntityStoreError.revisionExhausted) {
      _ = try limited.prepare(mute, account: account, order: 2)
    }
    #expect(limited.currentRevision == UInt64.max - 1)
    #expect(limited.projection(account: account, id: post)?.viewer.conversationMuted == nil)
    #expect(limited.projection(account: account, id: sibling)?.viewer.conversationMuted == nil)
  }
}
