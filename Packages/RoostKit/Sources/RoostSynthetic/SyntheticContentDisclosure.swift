#if DEBUG
  import Foundation
  public import RoostDomain
  import RoostProtocol
  import RoostIdentity

  /// Local-only declaration state for synthetic UI tests. It never contacts X.
  actor SyntheticContentDisclosure: ContentDisclosureManaging {
    private var value = ContentDisclosure(paidPromotion: false, aiGeneratedMedia: false)
    func refreshDisclosure(_ target: PostManagementTarget) -> DisclosureSnapshot {
      DisclosureSnapshot(target: target, disclosure: value)
    }
    func changeDisclosure(_ desired: ContentDisclosure, target: PostManagementTarget)
      -> DisclosureSnapshot
    {
      value = ContentDisclosure(
        paidPromotion: desired.paidPromotion, aiGeneratedMedia: desired.aiGeneratedMedia,
        aiDetectionSource: desired.aiGeneratedMedia ? "UserDeclared" : nil)
      return DisclosureSnapshot(target: target, disclosure: value)
    }
  }
#endif
