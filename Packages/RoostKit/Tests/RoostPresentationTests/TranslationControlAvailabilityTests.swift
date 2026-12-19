import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

/// Why some English posts show neither a translation nor a Translate control: X marks them
/// `is_translatable: false` for this account, and with X as the translator Roost offers no
/// request X would refuse. A post X says nothing about keeps the control; failures keep theirs
/// (`PostHeaderTranslationTests`: retry or settings).
@MainActor struct TranslationControlAvailabilityTests {
  private static let owner = AccountRef(
    id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)

  private static func post(translatable: Bool?) -> PostRowModel {
    PostRowModel(
      id: PostIdentity(postID: "SYNTHETIC-post"), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "SYNTHETIC-author"), name: "Reuters", username: "Reuters",
        avatar: nil, bio: nil, followers: nil, following: nil, verified: true, available: true),
      text: AttributedString("Oil prices pull back after gains."), createdAt: .now, counts: [:],
      media: [], quote: nil, repostedBy: nil, article: nil, available: true,
      translatable: translatable)
  }

  private static func controls(translatable: Bool?) -> Bool {
    PostTranslationSnapshot.resolve(
      post: post(translatable: translatable), expanded: false, previewOnly: false,
      focalTranslation: nil, preferences: nil, translationSettings: nil,
      translation: PostTranslationModel()
    ).hasTranslationControls
  }

  @Test func xsOwnNotTranslatableFlagIsTheOnlyReasonForNoControl() {
    #expect(!Self.controls(translatable: false))
    #expect(Self.controls(translatable: true))
    // A read that left the flag out still offers translation.
    #expect(Self.controls(translatable: nil))
  }
}
