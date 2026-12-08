import Foundation
public import RoostDomain
public import RoostIdentity

/// Relationships enter the store the way a fresh user lookup delivers them: as a committed read.
public func commitRelationships(
  _ patches: [RelationshipPatch], store: TimelineStore, account: AccountRef
) async throws {
  let query = QueryIdentity(
    account: account.id, timeline: .userLookupID, owner: patches.first?.user.userID)
  let binding = try await store.bind(slotID: UUID(), query: query, account: account)
  let ticket = try await store.begin(.refresh, binding: binding)
  var entities = EntityDelta()
  entities.relationships = patches
  try await store.commit(
    NormalizedBatch(
      entities: entities, patch: TimelinePatch(query: query, direction: .refresh, instructions: []),
      issues: []),
    ticket: ticket,
    lease: RequestLease(
      credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation))
  await store.unbind(binding)
}
