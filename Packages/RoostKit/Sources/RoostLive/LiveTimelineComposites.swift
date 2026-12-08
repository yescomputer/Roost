import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

extension LiveTimelineDataSource {
  /// An Explore segment or news story timeline names its own `timelineId`, so each page is one
  /// ExploreTimeline read: the directory or story is not fetched again to look it up.
  func exploreComposite(_ ticket: TimelineLoadTicket, browser: BrowserProfile) async throws
    -> TimelineReadDelivery
  {
    let query = ticket.binding.query
    guard query.account == ticket.binding.account.id, query.filter.isEmpty, query.topic == nil,
      let subject = query.owner, ExploreWire.identifier(subject),
      let selection = query.child, ExploreWire.identifier(selection),
      ticket.direction == .refresh || ticket.direction == .append
    else { throw ExploreError.staleTarget }
    if let cursor = ticket.cursor,
      cursor.context != ScopedDirectoryNormalizer.cursorContext(query)
    {
      throw ExploreError.staleTarget
    }
    guard
      let posts = try ReviewedTimelineCatalog.profile(
        EndpointRegistry.bundled.reviewed(.rweb094Web1), browser: browser,
        shape: .exploreTimeline, maximumRedirectHops: 0, maximumAttempts: 1,
        values: { request in
          var values: [String: JSONValue] = [
            "timelineId": .string(selection),
            "count": .integer(request.direction == .append ? 40 : 20),
          ]
          if request.direction == .append {
            guard let cursor = request.cursor, !cursor.token.isEmpty else {
              throw ExploreError.staleTarget
            }
            values["cursor"] = .string(cursor.token)
          }
          return values
        }), pipeline.permits(posts.endpoint), let transactions
    else { throw TimelineReadError.unconfigured }
    guard posts.acceptsCursor || ticket.direction == .refresh else {
      throw ExploreError.staleTarget
    }
    return try await attempt(
      ticket, profile: posts, browser: browser,
      payload: posts.payload(
        TimelinePageRequest(query: query, direction: ticket.direction, cursor: ticket.cursor)),
      transactions: TransactionContext(stamping: transactions, method: posts.endpoint.method))
  }

  /// Two reads started together for one page. Each has its own lease; the header's is checked
  /// and released once both arrive, so an account switch still invalidates the whole page.
  func concurrently(
    _ ticket: TimelineLoadTicket, browser: BrowserProfile,
    header: (profile: TimelineRequestProfile, payload: GraphQLPayload),
    posts: (profile: TimelineRequestProfile, payload: GraphQLPayload)
  ) async throws -> (header: TimelineReadDelivery, posts: TimelineReadDelivery) {
    let headerTransactions = transaction(header.profile)
    let postsTransactions = transaction(posts.profile)
    async let headerRead = attempt(
      ticket, profile: header.profile, browser: browser, payload: header.payload,
      transactions: headerTransactions, staged: true)
    async let postsRead = attempt(
      ticket, profile: posts.profile, browser: browser, payload: posts.payload,
      transactions: postsTransactions)
    let first: TimelineReadDelivery
    do { first = try await headerRead } catch {
      if let other = try? await postsRead { await release(other.lease) }
      throw error
    }
    let second: TimelineReadDelivery
    do { second = try await postsRead } catch {
      await release(first.lease)
      throw error
    }
    return (first, second)
  }

  /// Hands back the posts read with the combined batch, after the header's lease is checked.
  func settle(
    _ reads: (header: TimelineReadDelivery, posts: TimelineReadDelivery),
    combine: (NormalizedBatch, NormalizedBatch) throws -> NormalizedBatch
  ) async throws -> TimelineReadDelivery {
    do {
      var batch = try combine(reads.header.batch, reads.posts.batch)
      batch.requestObservation = reads.posts.batch.requestObservation
      try await validate(reads.header.lease)
      await release(reads.header.lease)
      return TimelineReadDelivery(
        batch: batch, lease: reads.posts.lease, receivedAt: reads.posts.receivedAt)
    } catch {
      await release(reads.header.lease)
      await release(reads.posts.lease)
      throw error
    }
  }

  /// A list's or community's header and its posts are read together.
  func headedPage(
    _ ticket: TimelineLoadTicket, header: TimelineRequestProfile,
    posts: TimelineRequestProfile, browser: BrowserProfile
  ) async throws -> TimelineReadDelivery {
    let page = TimelinePageRequest(query: ticket.binding.query, direction: .refresh, cursor: nil)
    let reads = try await concurrently(
      ticket, browser: browser, header: (header, try header.payload(page)),
      posts: (posts, try posts.payload(page)))
    return try await settle(reads) { try PageHeader.combining($0, with: $1) }
  }

  func transaction(_ profile: TimelineRequestProfile) -> TransactionContext? {
    profile.transactionIDs
      ? transactions.map { TransactionContext(stamping: $0, method: profile.endpoint.method) }
      : nil
  }

  /// A further page reads only the posts, under the account its cursor names. A first page
  /// reads the profile and its posts together when the account ID is known, and in sequence
  /// when only the username is. An account switch or unrelated credential replacement
  /// invalidates the whole composite result.
  func userPage(_ ticket: TimelineLoadTicket, browser: BrowserProfile) async throws
    -> TimelineReadDelivery
  {
    let query = ticket.binding.query
    let lookupTarget: EntityLookup
    let section: UserProfileSection?
    let filter: String
    var known: UserIdentity?
    switch TimelineQuery(query) {
    case .userByID(_, let user, let parsedSection, let parsedFilter):
      lookupTarget = .userByID(user)
      section = parsedSection
      filter = parsedFilter
      known = user
    case .userByUsername(_, let username, let parsedSection, let parsedFilter):
      lookupTarget = .userByUsername(username)
      section = parsedSection
      filter = parsedFilter
    default:
      unconfigured(ticket, contractID: nil, reason: "profile-request-unavailable")
      throw TimelineReadError.unconfigured
    }
    let lookupQuery = lookupTarget.queryIdentity(account: query.account)
    guard
      let postsKind = UserPostsKind(child: section?.rawValue, filter: filter),
      let lookup = catalog?.profile(for: lookupQuery, browser: browser),
      let posts = catalog?.profile(
        for: TimelineQuery.userPosts(account: query.account, owner: nil, kind: postsKind).cacheKey,
        browser: browser),
      pipeline.permits(lookup.endpoint), pipeline.permits(posts.endpoint),
      (!lookup.transactionIDs && !posts.transactionIDs) || transactions != nil,
      ticket.direction == .refresh || (ticket.direction == .append && posts.acceptsCursor)
    else {
      unconfigured(ticket, contractID: nil, reason: "profile-request-unavailable")
      throw TimelineReadError.unconfigured
    }
    func postsPayload(_ owner: UserIdentity, cursor: TimelineCursor?) throws -> GraphQLPayload {
      try posts.payload(
        TimelinePageRequest(
          query: TimelineQuery.userPosts(
            account: query.account, owner: owner.userID, kind: postsKind
          ).cacheKey,
          direction: ticket.direction, cursor: cursor))
    }
    let lookupPayload = try lookup.payload(
      TimelinePageRequest(query: lookupQuery, direction: .refresh, cursor: nil))
    if ticket.direction == .append {
      guard let cursor = ticket.cursor,
        let id = known?.userID ?? UserProfileNormalizer.cursorUser(cursor.context)
      else { throw NormalizationError.unexpectedIdentity }
      let user = known ?? UserIdentity(provider: query.account.provider, userID: id)
      guard
        cursor.context
          == UserProfileNormalizer.cursorContext(
            user, section: query.child, filter: query.filter)
      else { throw NormalizationError.unexpectedIdentity }
      return try await attempt(
        ticket, profile: posts, browser: browser, payload: postsPayload(user, cursor: cursor),
        transactions: transaction(posts),
        combine: { UserProfileNormalizer.continuing($0, user: user) })
    }
    if let known {
      let reads = try await concurrently(
        ticket, browser: browser, header: (lookup, lookupPayload),
        posts: (posts, try postsPayload(known, cursor: nil)))
      if let user = reads.header.batch.entities.users.first, user.id == known,
        case .value(.unavailable) = user.visibility
      {
        await release(reads.posts.lease)
        return unavailable(ticket, header: reads.header, profile: lookup)
      }
      return try await settle(reads) { header, posts in
        guard header.entities.users.first?.id == known else {
          throw NormalizationError.unexpectedIdentity
        }
        return try UserProfileNormalizer.combining(header, with: posts, reset: true)
      }
    }
    let header = try await attempt(
      ticket, profile: lookup, browser: browser,
      payload: lookupPayload, transactions: transaction(lookup), staged: true)
    do {
      guard let user = header.batch.entities.users.first else {
        throw NormalizationError.malformedInstructions
      }
      if case .value(.unavailable) = user.visibility {
        return unavailable(ticket, header: header, profile: lookup)
      }
      let headerBatch = header.batch
      return try await attempt(
        ticket, profile: posts, browser: browser, payload: postsPayload(user.id, cursor: nil),
        transactions: transaction(posts), continuing: header.lease,
        combine: { try UserProfileNormalizer.combining(headerBatch, with: $0, reset: true) })
    } catch {
      await release(header.lease)
      throw error
    }
  }

  /// An unavailable account's page: its header alone, with nothing further to load.
  private func unavailable(
    _ ticket: TimelineLoadTicket, header: TimelineReadDelivery, profile: TimelineRequestProfile
  ) -> TimelineReadDelivery {
    let batch = NormalizedBatch(
      entities: header.batch.entities,
      patch: TimelinePatch(
        query: ticket.binding.query, direction: ticket.direction,
        instructions: [.clear] + header.batch.patch.instructions
          + [.terminate(.append), .terminate(.prepend)]), issues: header.batch.issues)
    record(ticket, profile: profile, batch: batch)
    return TimelineReadDelivery(batch: batch, lease: header.lease, receivedAt: header.receivedAt)
  }
}
