import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

/// One object and one write lock per account session, shared by both toggles and the picker.
public actor LiveExploreSettings: ExploreSettingsChanging {
  public nonisolated var writableFields: Set<String> {
    Set(EndpointRegistry.bundled.reviewed(.xRest31Web1)?.requestVariables ?? [])
  }
  let reader: LiveExploreReads
  private let mutations = GuardedMutationExecutor<AccountRef, ExploreSettings>()
  private enum Edit: Sendable {
    case toggle(ExploreSetting, Bool)
    case place(ExploreLocation, ExploreLocationSelection)
    case clear, restore
    var diagnosticName: String {
      switch self {
      case .toggle: "toggle"
      case .place: "select"
      case .clear: "clear"
      case .restore: "restore"
      }
    }
  }
  private enum WriteStage: String { case prepare, baseline, target, dispatch, readBack, ownership }
  /// One intent owns both its baseline and its confirmed result. A lost response must never
  /// make a later edit borrow an earlier edit's baseline or discard the complete raw array.
  private struct PlaceWrite {
    let id = UUID()
    let before: ExploreSettings
    let target: String
    let exact: [JSONValue]?
    let restoring: Bool
    var applied: [JSONValue]?
    var observedAt: RequestObservation?
    var conflict = false
  }
  private var latest: [AccountRef: (value: ExploreSettings, observation: RequestObservation?)] = [:]
  private var placeWrites: [AccountRef: PlaceWrite] = [:]
  private var catalogs: [AccountRef: ExploreLocationSelection] = [:]
  private var searches: [AccountRef: UUID] = [:]
  private var retained: Set<AccountRef>?
  public init(context: LiveRequestContext) { reader = LiveExploreReads(context: context) }
  public func retain(_ owners: Set<AccountRef>) {
    retained = owners
    mutations.retain { owners.contains($0) }
    latest = latest.filter { owners.contains($0.key) }
    placeWrites = placeWrites.filter { owners.contains($0.key) }
    catalogs = catalogs.filter { owners.contains($0.key) }
    searches = searches.filter { owners.contains($0.key) }
  }

  private func recordLatest(
    _ value: ExploreSettings, observation: RequestObservation?, for owner: AccountRef
  ) {
    if let existing = latest[owner]?.observation {
      guard Self.after(observation, existing) else { return }
    }
    latest[owner] = (value, observation)
  }

  private static func placeIDs(_ places: [JSONValue]) -> [String] {
    places.compactMap { $0.at(["place_id"])?.stringValue }
  }

  public func read(owner: AccountRef, fresh: Bool = true) async throws -> ExploreRead<
    ExploreSettings
  > {
    guard retained?.contains(owner) != false else { throw OwnershipError.superseded }
    let result = try await reader.settings(owner: owner, fresh: fresh)
    guard retained?.contains(owner) != false else { throw OwnershipError.superseded }
    recordLatest(result.value, observation: result.observation, for: owner)
    if fresh, !mutations.isRunning(owner), let fence = mutations.unknownFence(for: owner),
      Self.after(result.observation, fence)
    {
      if var place = placeWrites[owner], place.applied == nil {
        let newer = place.observedAt.map { Self.after(result.observation, $0) } ?? true
        if newer {
          place.observedAt = result.observation
          if matches(
            result.value, before: place.before, key: "places", value: place.target,
            expectedPlaces: place.exact)
          {
            if place.restoring {
              placeWrites[owner] = nil
            } else {
              place.applied = result.value.places
              place.conflict = false
              placeWrites[owner] = place
            }
            mutations.clearUnknownBarrier(for: owner)
          } else {
            place.conflict = true
            placeWrites[owner] = place
          }
        }
      } else {
        mutations.clearUnknownBarrier(for: owner)
      }
    }
    if fresh, var place = placeWrites[owner], let applied = place.applied,
      let observed = place.observedAt, Self.after(result.observation, observed)
    {
      place.conflict = Self.placeIDs(applied) != Self.placeIDs(result.value.places)
      if !place.conflict { place.applied = result.value.places }
      place.observedAt = result.observation
      placeWrites[owner] = place
    }
    return ExploreRead(
      value: result.value, observation: result.observation,
      blocked: mutations.hasUnknownBarrier(owner))
  }
  public func locations(prefix: String, owner: AccountRef) async throws -> ExploreLocationSelection
  {
    guard retained?.contains(owner) != false else { throw OwnershipError.superseded }
    let ticket = UUID()
    searches[owner] = ticket
    catalogs[owner] = nil
    let result = try await reader.locations(prefix: prefix, owner: owner)
    try Task.checkCancellation()
    guard searches[owner] == ticket else { throw OwnershipError.superseded }
    let selection = ExploreLocationSelection(owner: owner, prefix: prefix, choices: result.value)
    catalogs[owner] = selection
    return selection
  }
  public func change(_ field: ExploreSetting, to value: Bool, owner: AccountRef) async
    -> PostActionResult<ExploreSettings>
  {
    await write(.toggle(field, value), owner: owner)
  }
  public func select(
    _ location: ExploreLocation, from selection: ExploreLocationSelection, owner: AccountRef
  ) async -> PostActionResult<ExploreSettings> {
    await write(.place(location, selection), owner: owner)
  }
  public func clearPlaces(owner: AccountRef) async -> PostActionResult<ExploreSettings> {
    await write(.clear, owner: owner)
  }
  public func restorePlaces(owner: AccountRef) async -> PostActionResult<ExploreSettings> {
    await write(.restore, owner: owner)
  }
  public func placesRecovery(owner: AccountRef, matching value: ExploreSettings?)
    -> ExplorePlacesRecovery
  {
    guard retained?.contains(owner) != false else { return .unavailable }
    if mutations.isRunning(owner) { return .awaitingRead }
    if mutations.hasUnknownBarrier(owner) {
      return placeWrites[owner]?.conflict == true ? .conflict : .awaitingRead
    }
    guard let place = placeWrites[owner] else { return .unavailable }
    guard !place.conflict, let applied = place.applied,
      let currentPlaces = value?.places, Self.placeIDs(applied) == Self.placeIDs(currentPlaces)
    else {
      return .conflict
    }
    return .available
  }
  private func write(_ edit: Edit, owner: AccountRef) async -> PostActionResult<ExploreSettings> {
    guard retained?.contains(owner) != false else {
      return .init(outcome: .notSent(.unavailable), dispatched: false)
    }
    let outcome = await mutations.execute(
      key: owner, owner: owner, observations: reader.sender.observations
    ) { dispatch in
      var previousPlaces: PlaceWrite?
      var preparedPlaces: UUID?
      var captured: SessionRequest?
      var acknowledged = false
      var stage = WriteStage.prepare
      do {
        guard let browser = await reader.sender.service.browserProfile(for: owner),
          let record = EndpointRegistry.bundled.reviewed(.xRest31Web1),
          let url = record.baseURL
        else { throw ExploreError.unavailable }
        let lease = try await reader.sender.service.beginRequest(owner: owner, scope: .background)
        captured = lease
        stage = .baseline
        let before: ExploreSettings
        if let cached = latest[owner]?.value {
          before = cached
        } else {
          before = try await read(owner: owner, fresh: true).value
        }
        stage = .target
        let key: String
        let value: String
        let expectedPlaces: [JSONValue]?
        let updated: ExploreSettings
        switch edit {
        case .toggle(let field, let enabled):
          key = field.rawValue
          value = enabled ? "true" : "false"
          expectedPlaces = nil
          updated =
            field == .currentLocation
            ? before.changing(useCurrentLocation: enabled)
            : before.changing(usePersonalizedTrends: enabled)
        case .place(let location, let selection):
          try validate(location, selection: selection, owner: owner)
          key = "places"
          value = location.id
          expectedPlaces = nil
          updated = before.changing(places: [
            .object(["name": .string(location.name), "place_id": .string(location.id)])
          ])
        case .clear:
          key = "places"
          value = "0"
          expectedPlaces = []
          updated = before.changing(places: [])
        case .restore:
          guard let place = placeWrites[owner], !place.conflict,
            let applied = place.applied, Self.placeIDs(applied) == Self.placeIDs(before.places)
          else {
            throw ExploreError.staleTarget
          }
          expectedPlaces = place.before.places
          let ids = try place.before.places.map { row in
            guard let id = row.at(["place_id"])?.stringValue, !id.contains(","), id != "0" else {
              throw ExploreError.incomplete
            }
            return id
          }
          key = "places"
          value = ids.isEmpty ? "0" : ids.joined(separator: ",")
          updated = before.changing(places: place.before.places)
        }
        let fields = try record.variables(adding: [key: .string(value)])
        let body = FormEncoder.encode(
          try fields.sorted { $0.key < $1.key }.map {
            guard let text = $0.value.stringValue else { throw ExploreError.malformed }
            return FormField($0.key, text)
          })
        let endpoint = try record.writeEndpoint(
          url: url, browser: browser, graphQL: false, maximumBytes: 1024 * 1024,
          timeout: "explore-settings-write", response: .empty)
        try await reader.sender.service.validateRequest(lease)
        if key == "places" {
          let restoring: Bool
          if case .restore = edit { restoring = true } else { restoring = false }
          let place = PlaceWrite(
            before: before, target: value, exact: expectedPlaces, restoring: restoring)
          previousPlaces = placeWrites[owner]
          placeWrites[owner] = place
          preparedPlaces = place.id
        }
        stage = .dispatch
        try await reader.sender.send(
          endpoint, bearer: .webClient, transactionIDs: true, owner: owner, browser: browser,
          scope: .background,
          challengePolicy: .stopWithoutReplay,
          beforeSend: {
            try await self.reader.sender.service.validateRequest(lease)
            if case .place(let location, let selection) = edit {
              try await self.validate(location, selection: selection, owner: owner)
            }
          }, wasDispatched: { dispatch.mark() }, record: { _, _ in },
          build: { .post(url, body: body, contentType: "application/x-www-form-urlencoded") },
          decode: { envelope in
            guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
              envelope.error.decodeIssues.isEmpty, envelope.error.transportFailure == nil,
              envelope.data == nil
            else { throw RequestFailure.envelope(envelope.error) }
            try ExploreSettingsAcknowledgement.decode(envelope.body)
          })
        acknowledged = true
        let observation = try reader.sender.observations.begin(owner)
        stage = .ownership
        try await reader.sender.service.validateRequest(lease)
        try Task.checkCancellation()
        await reader.sender.service.finishRequest(lease)
        guard retained?.contains(owner) != false else { throw OwnershipError.superseded }
        recordLatest(updated, observation: observation, for: owner)
        if var place = placeWrites[owner], place.id == preparedPlaces {
          if place.restoring {
            placeWrites[owner] = nil
          } else {
            place.applied = updated.places
            place.observedAt = observation
            placeWrites[owner] = place
          }
        }
        reader.sender.recordSettingsOutcome(
          contractID: "X-REST-31", action: "explore-" + edit.diagnosticName,
          outcome: "confirmed-ack", httpStatus: 200, serviceCodes: [])
        return .init(
          outcome: .confirmed(.ack), dispatched: true, value: updated,
          observation: observation)
      } catch {
        reader.sender.recordExploreFailure(
          action: "explore-" + edit.diagnosticName + "-" + stage.rawValue, error: error)
        var valid = true
        if let captured {
          do { try await reader.sender.service.validateRequest(captured) } catch { valid = false }
          await reader.sender.service.finishRequest(captured)
        }
        var result: PostActionResult<ExploreSettings> = dispatch.failure(
          valid ? error : OwnershipError.superseded, acknowledged: acknowledged)
        if result.outcome == .unknown { latest[owner] = nil }
        if valid, !result.dispatched, let failure = error as? ExploreError {
          let category: FailureCategory
          switch failure {
          case .staleTarget, .conflict: category = .changed
          case .incomplete, .malformed: category = .invalidState
          case .pending: category = .busy
          case .unavailable: category = .unavailable
          }
          result = .init(attempt: result.attempt, outcome: .notSent(category), dispatched: false)
        }
        if result.outcome != .unknown, let preparedPlaces, placeWrites[owner]?.id == preparedPlaces,
          retained?.contains(owner) != false
        {
          placeWrites[owner] = previousPlaces
        }
        return result
      }
    }
    if retained?.contains(owner) == false {
      mutations.clearUnknownBarrier(for: owner)
    }
    return outcome
  }
  private func validate(
    _ location: ExploreLocation, selection: ExploreLocationSelection, owner: AccountRef
  ) throws {
    guard selection.owner == owner, catalogs[owner] == selection,
      selection.choices.contains(location)
    else {
      throw ExploreError.staleTarget
    }
  }
  private static func after(_ observation: RequestObservation?, _ fence: RequestObservation) -> Bool
  {
    guard let observation else { return false }
    return observation.owner == fence.owner && observation.clock == fence.clock
      && observation.sequence > fence.sequence
  }
  private func matches(
    _ after: ExploreSettings, before: ExploreSettings, key: String, value: String,
    expectedPlaces: [JSONValue]?
  ) -> Bool {
    guard after.isStoriesAvailable == before.isStoriesAvailable,
      after.isUnifiedTrends == before.isUnifiedTrends,
      after.useFunModeStories == before.useFunModeStories,
      after.useCurrentLocation
        == (key == "use_current_location" ? value == "true" : before.useCurrentLocation),
      after.usePersonalizedTrends
        == (key == "use_personalized_trends" ? value == "true" : before.usePersonalizedTrends)
    else { return false }
    if let expectedPlaces { return after.places == expectedPlaces }
    if key != "places" { return after.places == before.places }
    return after.places.compactMap { $0.at(["place_id"])?.stringValue } == [value]
  }
}
