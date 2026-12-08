import Foundation
public import RoostDomain
public import RoostIdentity

/// Executes single-entity lookups directly against a `TimelineDataSource`, validating and
/// releasing the request lease without opening a temporary `TimelineStore` page slot.
public nonisolated struct DataSourceEntityLookup: EntityLookupSource {
  private let dataSource: any TimelineDataSource

  public init(dataSource: any TimelineDataSource) {
    self.dataSource = dataSource
  }

  public func lookup(_ target: EntityLookup, owner: AccountRef) async throws -> EntityDelta {
    try await lookupBatch(target, owner: owner).entities
  }

  public func lookupBatch(_ target: EntityLookup, owner: AccountRef) async throws -> NormalizedBatch
  {
    let ticket = try TimelineLoadTicket.singleLookup(
      query: target.queryIdentity(account: owner.id), account: owner)
    let delivery = try await dataSource.fetch(ticket)
    do {
      try await dataSource.validate(delivery.lease)
      await dataSource.release(delivery.lease)
      return delivery.batch
    } catch {
      await dataSource.release(delivery.lease)
      throw error
    }
  }
}
