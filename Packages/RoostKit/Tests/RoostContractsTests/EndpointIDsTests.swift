import RoostContracts
import Testing

struct EndpointIDsTests {
  @Test func everyGeneratedEndpointIDResolvesInBundledRegistryAndIsDisjointFromPlanned() throws {
    #expect(!EndpointID.allCases.isEmpty)
    for id in EndpointID.allCases {
      let record = try #require(EndpointRegistry.bundled.reviewed(id))
      #expect(record.id == id.rawValue)
      #expect(try EndpointRegistry.bundled.require(id) == record)
    }
    let enabledSet = Set(EndpointID.allCases.map(\.rawValue))
    let plannedSet = Set(PlannedEndpointID.allCases.map(\.rawValue))
    #expect(!plannedSet.isEmpty)
    #expect(enabledSet.isDisjoint(with: plannedSet))
  }
}
