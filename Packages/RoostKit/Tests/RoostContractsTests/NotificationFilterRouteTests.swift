import RoostContracts
import RoostIdentity
import Testing

struct NotificationFilterRouteTests {
  @Test func singleKeyAdvancedFormRejectsBatchAndUnexpectedTypes() throws {
    let record = try #require(EndpointRegistry.bundled.reviewed(.xRest23Web2))
    #expect(
      try record.variables(adding: ["filter_new_users": .string("true")]) == [
        "filter_new_users": .string("true")
      ])
    #expect(throws: ReviewedEndpointError.self) {
      try record.variables(adding: [
        "filter_new_users": .string("true"), "filter_not_following": .string("true"),
      ])
    }
    #expect(throws: ReviewedEndpointError.self) {
      try record.variables(adding: ["filter_new_users": .bool(true)])
    }
  }
  @Test(
    arguments: [EndpointID.rweb088Web1, .rweb089Web2],
    ["", "86400000", "604800000", "2592000000"])
  func durationAndExplicitEmptyAnyoneOptionsAreClosedAndPreserved(
    _ id: EndpointID, _ duration: String
  ) throws {
    let record = try #require(EndpointRegistry.bundled.reviewed(id))
    var values: [String: JSONValue] = [
      id == .rweb088Web1 ? "keyword" : "id": .string("SYNTHETIC-opaque"),
      "mute_surfaces": .string("notifications,home_timeline,tweet_replies"),
      "mute_options": .string(""), "duration": .string(duration),
    ]
    #expect(try record.variables(adding: values)["duration"] == .string(duration))
    #expect(try record.variables(adding: values)["mute_options"] == .string(""))
    values["duration"] = .string("86400")
    #expect(throws: ReviewedEndpointError.self) { try record.variables(adding: values) }
    values["duration"] = .string(duration)
    values["mute_options"] = nil
    #expect(throws: ReviewedEndpointError.self) { try record.variables(adding: values) }
  }
  @Test func qualityWriteIncludesOnlyObservedFlagsAndTheRequestedEnum() throws {
    let record = try #require(EndpointRegistry.bundled.reviewed(.xRest01Web4))
    let values = try record.variables(adding: ["universal_quality_filtering": .string("disabled")])
    #expect(values.count == 7 && values["display_sensitive_media"] == nil)
    #expect(throws: ReviewedEndpointError.self) {
      try record.variables(adding: ["display_sensitive_media": .string("true")])
    }
  }
  @Test func destroyAcceptsOneOpaqueIdentityAndCannotBecomeABatchDelete() throws {
    let record = try #require(EndpointRegistry.bundled.reviewed(.rweb090Web1))
    #expect(
      try record.variables(adding: ["ids": .string("SYNTHETIC:opaque/id")])["ids"]
        == .string("SYNTHETIC:opaque/id"))
    #expect(throws: ReviewedEndpointError.self) {
      try record.variables(adding: ["ids": .string("SYNTHETIC-one,SYNTHETIC-two")])
    }
  }
  @Test func onlyUpdatesCanOmitDurationAndOmissionIsDifferentFromPermanent() throws {
    let update = try #require(EndpointRegistry.bundled.reviewed(.rweb089Web2))
    var values: [String: JSONValue] = [
      "id": .string("SYNTHETIC-word"), "mute_surfaces": .string("notifications"),
      "mute_options": .string(""),
    ]
    #expect(try update.variables(adding: values) == values)
    for key in values.keys {
      var incomplete = values
      incomplete[key] = nil
      #expect(throws: ReviewedEndpointError.self) { try update.variables(adding: incomplete) }
    }
    values["duration"] = .null
    #expect(throws: ReviewedEndpointError.self) { try update.variables(adding: values) }
    values["duration"] = .string("")
    #expect(try update.variables(adding: values)["duration"] == .string(""))
    values["duration"] = nil
    values["id"] = nil
    values["keyword"] = .string("SYNTHETIC-word")
    let create = try #require(EndpointRegistry.bundled.reviewed(.rweb088Web1))
    #expect(throws: ReviewedEndpointError.self) { try create.variables(adding: values) }
  }
}
