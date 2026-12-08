#if DEBUG
  import RoostLive
  public import RoostPlatform
  public import Foundation
  public import RoostDomain
  public import RoostIdentity
  import RoostNetworking
  import RoostProtocol
  import RoostText
  import Synchronization

  /// Local UI-test pages only. Built-in synthetic payloads go through the real normalizers and the
  /// account's request ownership, so pages, caches and navigation run as they would with live
  /// data, but no request is sent to X. Bookmarks always ask for verification on a reserved
  /// `.invalid` host (RFC 6761), so the bridge and its sheet run while the page itself can only
  /// fail to load.
  public nonisolated struct SyntheticTimelineDataSource: TimelineDataSource {
    public static var challengePage: URL {
      if let port = LocalTLSValidation.port(for: .challenge) {
        return LocalTLSValidation.url(for: .challenge, port: port)
      }
      return URL(string: "https://roost-synthetic.invalid/")!
    }
    private let service: AccountService
    private let challenges: ChallengeCoordinator
    private let extraPosts: Int
    private let network: SyntheticNetworkDrop?
    private let newPosts: Bool
    private let reposts: Bool
    private let writes: SyntheticWrites?
    private let lists: SyntheticListManagement?
    private let communityPosts: SyntheticThreadPosts?
    private let once = SyntheticOnce()
    private let pollDeadlines = SyntheticPollDeadlines()
    private let postActionsMode: String
    private let profileMode: String
    private let searchListsMode: String

    /// `extraPosts` fills home, search, bookmarks and the matching authors' profiles for scrolling.
    /// With `network`, reads fail the way they do without a path until that network returns.
    /// With `newPosts`, every For You read after the first in a launch also brings newer posts
    /// above the others, as a refresh does once new posts have arrived.
    /// With `writes`, posts read back as the synthetic writes left them.
    public init(
      service: AccountService, challenges: ChallengeCoordinator, extraPosts: Int = 0,
      network: SyntheticNetworkDrop? = nil, newPosts: Bool = false,
      reposts: Bool = false,
      writes: SyntheticWrites? = nil, lists: SyntheticListManagement? = nil,
      communityPosts: SyntheticThreadPosts? = nil, postActionsMode: String = "success",
      profileMode: String = "success", searchListsMode: String = "success"
    ) {
      self.service = service
      self.challenges = challenges
      self.extraPosts = extraPosts
      self.network = network
      self.newPosts = newPosts
      self.reposts = reposts
      self.writes = writes
      self.lists = lists
      self.communityPosts = communityPosts
      self.postActionsMode = postActionsMode
      self.profileMode = profileMode
      self.searchListsMode = searchListsMode
    }

    public func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
      if let network, !network.isOnline {
        network.readFailed()
        throw URLError(.notConnectedToInternet)
      }
      let query = ticket.binding.query
      if postActionsMode == "first-read-tls", SyntheticTimelines.isForYou(query),
        once.first("for-you-tls-failure")
      {
        throw URLError(.secureConnectionFailed)
      }
      if searchListsMode == "bookmark-error", query.timeline == .bookmarks, query.child == "search",
        once.first("bookmark-search-failure")
      {
        throw URLError(.badServerResponse)
      }
      if searchListsMode == "bookmark-throttle", query.timeline == .bookmarks,
        query.child == "search", once.first("bookmark-search-throttle")
      {
        throw RequestFailure.scheduling(.localThrottle(retryAfter: .seconds(15)))
      }
      let profileExtra =
        ([TimelineKind.user, .userName].contains(query.timeline) && query.child == "reposts")
        || (query.timeline == .userDirectory && ["verified", "known"].contains(query.child ?? ""))
      if profileExtra, profileMode == "error" { throw URLError(.notConnectedToInternet) }
      if query.timeline == .post, postActionsMode == "download-unknown-failed" {
        throw URLError(.timedOut)
      }
      if !query.excludedTopicIDs.isEmpty {
        guard SyntheticTimelines.isForYou(query),
          Set(query.excludedTopicIDs).isSubset(of: ["SYNTHETIC-SPORTS", "SYNTHETIC-TECHNOLOGY"])
        else { throw TimelineReadError.unconfigured }
      }
      let arrived =
        newPosts && SyntheticTimelines.isForYou(query)
        && (ticket.direction == .refresh || ticket.direction == .prepend)
        && !once.first("for-you-read")
      let refreshedDeletionQuote =
        query.timeline == .post && query.owner == "800036"
        && !once.first("deletion-quote-read")
      let refreshedInteractionQuote =
        query.timeline == .post && query.owner == "800037"
        && !once.first("interaction-quote-read-" + query.account.userID)
      let createdPost = await communityPosts?.postPage(query: query)
      let listPage = await lists?.page(query: query, direction: ticket.direction)
      guard
        var page = createdPost ?? listPage ?? writes?.choiceImagePage(for: query)
          ?? SyntheticTimelines.page(
            for: query, direction: ticket.direction, extraPosts: extraPosts, newPosts: arrived,
            reposts: reposts, refreshedDeletionQuote: refreshedDeletionQuote,
            refreshedInteractionQuote: refreshedInteractionQuote,
            emptyProfile: profileExtra && profileMode == "empty",
            unreadNotifications: searchListsMode == "notification-badges",
            emptyBookmarkSearch: searchListsMode == "bookmark-empty",
            emptyBookmarkPage: searchListsMode == "bookmark-empty-page")
      else {
        throw TimelineReadError.unconfigured
      }
      if query.timeline == .community, let id = query.owner, let communityPosts {
        let extra = await communityPosts.communityEntries(account: query.account, community: id)
        if !extra.isEmpty, var root = page.payload.objectValue,
          var synthetic = root["synthetic"]?.objectValue,
          var timeline = synthetic["timeline"]?.objectValue,
          var instructions = timeline["instructions"]?.arrayValue,
          var first = instructions.first?.objectValue,
          let entries = first["entries"]?.arrayValue
        {
          first["entries"] = .array(extra + entries)
          instructions[0] = .object(first)
          timeline["instructions"] = .array(instructions)
          synthetic["timeline"] = .object(timeline)
          root["synthetic"] = .object(synthetic)
          page.payload = .object(root)
        }
      }
      if let key = page.failsOnce, once.first(key) { throw URLError(.badServerResponse) }
      return try await performWithChallengeRecovery(
        coordinator: challenges, account: ticket.binding.account
      ) {
        let request = try await service.beginRequest(
          owner: ticket.binding.account, scope: .page, queryGeneration: ticket.generation)
        do {
          if page.challenged {
            throw RequestFailure.challenged(
              ChallengeSignal(
                url: Self.challengePage, status: 403, authMode: .cookie, credentialRevision: nil))
          }
          let context = NormalizationContext(
            query: query, direction: ticket.direction,
            responseRevision: request.lease.requestID.uuidString)
          // These deep-only deletion recovery pages deliberately return stale original
          // bodies, even after a delete. The client's tombstone must suppress them for
          // the deleting account without changing another account's cache partition.
          let staleDeletedBodies: Set<String> =
            query.timeline == .post && ["800006", "800036"].contains(query.owner ?? "")
            ? ["800006"] : []
          var batch = try await page.shape.normalize(
            writes?.apply(
              to: page.payload, account: query.account, preservingDeletedBodies: staleDeletedBodies)
              ?? page.payload, profile: SyntheticTimelines.profile,
            context: context)
          var entities = batch.entities
          for index in entities.posts.indices {
            if ["poll-expiring", "poll-ended"].contains(postActionsMode),
              case .value(let card) = entities.posts[index].card, let poll = card.poll
            {
              let deadline = pollDeadlines.value(
                for: entities.posts[index].id, ended: postActionsMode == "poll-ended")
              entities.posts[index].card = .value(
                card.replacingPoll(
                  PostPoll(
                    id: poll.id, choices: poll.choices, endsAt: deadline,
                    durationMinutes: poll.durationMinutes, countsAreFinal: poll.countsAreFinal,
                    name: poll.name, api: poll.api, selectedChoiceID: poll.selectedChoiceID,
                    selectionIsValid: poll.selectionIsValid)))
            }
            if case .value(let items) = entities.posts[index].media {
              entities.posts[index].media = .value(
                items.map { item in
                  guard item.kind == .video else { return item }
                  let permission: Bool?
                  if postActionsMode == "download-denied" {
                    permission = false
                  } else if postActionsMode.hasPrefix("download-unknown-") {
                    if query.timeline != .post {
                      permission = nil
                    } else if postActionsMode == "download-unknown-allowed" {
                      permission = true
                    } else if postActionsMode == "download-unknown-denied" {
                      permission = false
                    } else {
                      permission = nil
                    }
                  } else {
                    permission = true
                  }
                  return item.replacingDownloadPermission(
                    permission, complete: query.timeline == .post)
                })
            }
          }
          if postActionsMode == "mute-read" {
            for index in entities.postViewers.indices {
              entities.postViewers[index].conversationMuted = .value(false)
            }
          }
          batch = NormalizedBatch(entities: entities, patch: batch.patch, issues: batch.issues)
          if SyntheticTimelines.isForYou(query) {
            let instructions = batch.patch.instructions.map { instruction -> TimelineInstruction in
              guard case .add(let entries) = instruction else { return instruction }
              return .add(
                entries.map { entry in
                  var value = entry
                  if case .item(.post) = value.content {
                    value.feedback = SyntheticFeedbackTree.value
                  }
                  return value
                })
            }
            batch = NormalizedBatch(
              entities: batch.entities,
              patch: TimelinePatch(
                query: query,
                direction: ticket.direction, instructions: instructions,
                cursors: batch.patch.cursors), issues: batch.issues)
          }
          if let header = page.header {
            let normalized = try await page.headerShape.normalize(
              writes?.apply(to: header, account: query.account) ?? header,
              profile: SyntheticTimelines.profile, context: context)
            if page.headerShape == .userProfile {
              batch = try UserProfileNormalizer.combining(
                normalized, with: batch,
                reset: ticket.direction == .refresh)
            } else {
              batch = try PageHeader.combining(normalized, with: batch)
            }
          }
          try await service.validateRequest(request)
          return TimelineReadDelivery(batch: batch, lease: request.lease, receivedAt: Date())
        } catch {
          await service.finishRequest(request)
          throw error
        }
      }
    }

    public func validate(_ lease: RequestLease) async throws {
      try await service.validateRequest(SessionRequest(lease: lease, scope: .page))
    }

    public func release(_ lease: RequestLease) async {
      await service.finishRequest(id: lease.requestID, account: lease.credential)
    }
  }

  /// Debug-only stand-in for server approval. Requests never change membership to Member.
  public nonisolated struct SyntheticApprovalCommunityMembership: CommunityMembershipChanging {
    public let requestsAvailable = true
    private let writes: SyntheticWrites
    public init(writes: SyntheticWrites) { self.writes = writes }
    public func setMember(_ desired: Bool, community: String, owner: AccountRef) async throws {
      try await Task.sleep(for: .milliseconds(300))
      writes.joinCommunity(desired, community: community, account: owner.id)
    }
    public func requestToJoin(answer: String, community: String, owner: AccountRef) async throws {
      guard community == "600003" else { throw PublishingError.unavailable }
      try await Task.sleep(for: .milliseconds(300))
      try writes.requestCommunity(community, account: owner.id)
    }
  }

  /// What synthetic likes, reposts and bookmarks changed, so later synthetic reads answer as X
  /// would after them: the post's own flags and, from the synthetic data's unliked and

  /// Which one-time synthetic events (a first read, a page's single failure) already happened
  /// in this launch.
  nonisolated final class SyntheticOnce: Sendable {
    private let happened = Mutex<Set<String>>([])
    /// True only the first time `key` is asked for.
    func first(_ key: String) -> Bool { happened.withLock { $0.insert(key).inserted } }
  }

  nonisolated final class SyntheticPollDeadlines: Sendable {
    private let dates = Mutex<[PostIdentity: Date]>([:])
    func value(for post: PostIdentity, ended: Bool) -> Date {
      dates.withLock {
        if let date = $0[post] { return date }
        let date = Date().addingTimeInterval(ended ? -60 : 20)
        $0[post] = date
        return date
      }
    }
  }

#endif
