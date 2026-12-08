#if DEBUG
  import RoostLive
  import Foundation
  import RoostContracts
  public import RoostDomain
  public import RoostIdentity
  import RoostNetworking
  import RoostProtocol
  import Synchronization
  import RoostPlatform
  /// Synthetic UI-test directory. These values never leave the local test namespace.
  public nonisolated struct SyntheticSnoozeTopicSource: SnoozeTopicSource {
    public init() {}
    public func read(owner: AccountRef) async throws -> [SnoozeTopic] {
      try Task.checkCancellation()
      return [
        SnoozeTopic(id: "SYNTHETIC-SPORTS", label: "Sports", iconName: "synthetic"),
        SnoozeTopic(id: "SYNTHETIC-TECHNOLOGY", label: "Technology", iconName: "synthetic"),
      ]
    }
  }
#endif
