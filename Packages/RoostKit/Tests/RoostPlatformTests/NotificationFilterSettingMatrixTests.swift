import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct NotificationFilterSettingMatrixTests
{
  enum Setting: Sendable, CaseIterable {
    case quality, notFollowing, notFollowedBy, newUsers, defaultImage, noEmail, noPhone
    var advanced: AdvancedNotificationFilter? {
      switch self {
      case .quality: nil
      case .notFollowing: .notFollowing
      case .notFollowedBy: .notFollowedBy
      case .newUsers: .newUsers
      case .defaultImage: .defaultProfileImage
      case .noEmail: .noConfirmedEmail
      case .noPhone: .noConfirmedPhone
      }
    }
  }
  enum Scenario: Sendable, CaseIterable {
    case match, refused, unknown, missingRead, preserved, concurrentOtherField
  }
  @Test(
    arguments: Setting.allCases.flatMap { field in [false, true].map { (field, $0) } },
    Scenario.allCases)
  func eachSettingAndDirectionHasMatchingRefusalUnknownMissingPreservationAndConflictEvidence(
    _ target: (Setting, Bool), _ scenario: Scenario
  ) async throws {
    let (field, desired) = target
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let original = Dictionary(
      uniqueKeysWithValues: AdvancedNotificationFilter.allCases.enumerated().map {
        ($0.element.rawValue, $0.offset.isMultiple(of: 2))
      })
    await s.transport.setQuality(!desired)
    var before = original
    if let advanced = field.advanced { before[advanced.rawValue] = !desired }
    await s.transport.setAdvanced(before)
    let fault: PostActionFault =
      switch scenario {
      case .refused: .refusal
      case .unknown: .timeout
      case .missingRead: .missingACK
      default: .none
      }
    if scenario == .concurrentOtherField {
      if let changed = field.advanced {
        let other = try #require(AdvancedNotificationFilter.allCases.first { $0 != changed })
        var concurrent = before
        concurrent[changed.rawValue] = desired
        concurrent[other.rawValue] = !(before[other.rawValue] ?? false)
        let after = concurrent
        await s.transport.configure(
          fault, after: { write in if write { await s.transport.setAdvanced(after) } })
      } else {
        await s.transport.configure(
          fault, after: { write in if write { await s.transport.setSensitive(true) } })
      }
    } else {
      await s.transport.configure(fault)
    }
    let outcome: PostActionOutcome
    if let advanced = field.advanced {
      let result = await s.settings.changeAdvanced(advanced, value: desired, owner: s.base.owner)
      outcome = result.outcome
      if scenario == .match || scenario == .preserved {
        #expect(
          result.value?.values == before.merging([advanced.rawValue: desired]) { _, new in new })
      } else if scenario == .concurrentOtherField {
        #expect(result.value?.values[advanced.rawValue] == desired)
      }
    } else {
      let result = await s.settings.changeQuality(desired, owner: s.base.owner)
      outcome = result.outcome
      if scenario == .match || scenario == .preserved || scenario == .concurrentOtherField {
        #expect(result.value == desired)
      }
    }
    let unknown = [.unknown, .missingRead].contains(scenario)
    #expect(
      outcome
        == (scenario == .refused ? .refused([186]) : unknown ? .unknown : .confirmed(.ack)))
    #expect(await s.transport.writes == 1)
    let request = try #require(await s.transport.requests.first { $0.httpMethod == "POST" })
    let form = await s.transport.fields(request)
    if let advanced = field.advanced {
      #expect(form == [advanced.rawValue: desired ? "true" : "false"])
    } else {
      #expect(
        form["universal_quality_filtering"] == (desired ? "enabled" : "disabled")
          && form["display_sensitive_media"] == nil)
    }
  }
}
