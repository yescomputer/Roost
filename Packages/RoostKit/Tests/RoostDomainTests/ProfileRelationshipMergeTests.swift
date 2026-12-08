import Foundation
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostDomain

struct ProfileRelationshipMergeTests {
  let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
  let target = UserIdentity(userID: "SYNTHETIC-target")
  @Test(arguments: [RelationshipField.following, .wantsReposts], [false, true])
  func missingAndNullNeverEraseObservedRelationshipFactsOrAdvanceTheirFieldOrder(
    _ field: RelationshipField, _ value: Bool
  ) throws {
    var store = EntityStore()
    let clock = RequestObservationClock()
    let old = try clock.begin(owner)
    let later = try clock.begin(owner)
    for input in [FieldInput<Bool>.missing, .null] {
      var delta = EntityDelta()
      delta.relationships = [
        RelationshipPatch(
          account: owner.id, user: target, fetchedAt: Date(), fields: [field: .value(value)])
      ]
      try store.apply(delta, account: owner.id, order: 1, observation: old)
      delta.relationships[0].fields[field] = input
      try store.apply(delta, account: owner.id, order: 2, observation: later)
      #expect(store.relationships(account: owner.id)[target]?.fields[field] == value)
      delta.relationships[0].fields[field] = .value(!value)
      try store.apply(delta, account: owner.id, order: 3, observation: old)
      #expect(store.relationships(account: owner.id)[target]?.fields[field] == !value)
    }
  }
  @Test(arguments: [false, true])
  func realInitiationOrderWinsOverConsumerInstallationOrderIndependentlyPerField(_ value: Bool)
    throws
  {
    var store = EntityStore()
    let clock = RequestObservationClock()
    let old = try clock.begin(owner)
    let new = try clock.begin(owner)
    var delta = EntityDelta()
    delta.relationships = [
      RelationshipPatch(
        account: owner.id, user: target, fetchedAt: Date(), fields: [.wantsReposts: .value(value)])
    ]
    try store.apply(delta, account: owner.id, order: 1, observation: new)
    delta.relationships[0].fields = [.following: .value(true), .wantsReposts: .value(!value)]
    try store.apply(delta, account: owner.id, order: 2, observation: old)
    #expect(store.relationships(account: owner.id)[target]?.fields[.wantsReposts] == value)
    #expect(store.relationships(account: owner.id)[target]?.fields[.following] == true)
    delta.relationships[0].fields = [.wantsReposts: .value(!value)]
    try store.apply(delta, account: owner.id, order: 3)
    #expect(store.relationships(account: owner.id)[target]?.fields[.wantsReposts] == value)
    #expect(store.relationships(account: AccountID(userID: "SYNTHETIC-other")).isEmpty)
  }
}
