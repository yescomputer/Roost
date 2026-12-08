import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostUI

@MainActor struct ProfileEditorModelTests {
  private actor Editor: OwnProfileEditing {
    let owner: AccountRef
    var fields = OwnProfileFields(name: "Original", bio: "Before", location: "", website: "")
    var receipt: ProfileEditReceipt?
    var saves = 0
    var resolutions = 0
    var banner: String
    let removeBannerAvailable = true
    var imageSaves = 0
    var succeeds = false
    let imagesAvailable = true
    let bannerAvailable = true
    func succeed() { succeeds = true }
    init(owner: AccountRef, banner: String = "") {
      self.owner = owner
      self.banner = banner
    }
    func pending(owner: AccountRef) throws -> ProfileEditReceipt? {
      guard self.owner == owner else { throw OwnershipError.superseded }
      return receipt
    }
    func read(username: String, owner: AccountRef) throws -> OwnProfileSnapshot {
      guard self.owner == owner else { throw OwnershipError.superseded }
      var patch = UserPatch(id: UserIdentity(userID: owner.id.userID), fetchedAt: Date())
      patch.name = .value(fields.name)
      return OwnProfileSnapshot(
        owner: owner, username: username, fields: fields,
        birthdate: ProfileBirthdate(
          day: 1, month: 1, year: 1990, visibility: "self", yearVisibility: "self"),
        avatar: "", banner: banner, patch: patch)
    }
    func save(_ fields: OwnProfileFields, baseline: OwnProfileSnapshot) throws -> ProfileEditResult
    {
      saves += 1
      if succeeds {
        self.fields = fields
        return ProfileEditResult(
          snapshot: try read(username: baseline.username, owner: owner), cacheSaved: true)
      }
      receipt = ProfileEditReceipt(fields: fields)
      throw ProfileEditingError.uncertain
    }
    func useCurrent(username: String, owner: AccountRef) throws -> OwnProfileSnapshot {
      resolutions += 1
      receipt = nil
      return try read(username: username, owner: owner)
    }
    func saveImage(_ change: ProfileImageChange, baseline: OwnProfileSnapshot) throws
      -> ProfileEditResult
    {
      imageSaves += 1
      if succeeds {
        banner = ""
        return ProfileEditResult(
          snapshot: try read(username: baseline.username, owner: owner), cacheSaved: true)
      }
      receipt = ProfileEditReceipt(fields: baseline.fields, action: change.action)
      throw ProfileEditingError.uncertain
    }
  }
  private let owner = AccountRef(id: AccountID(userID: "profile-model-owner"), sessionGeneration: 1)
  @Test func confirmedSavesAllowAnotherEditAndImageChangeWithoutReopening() async {
    let editor = Editor(owner: owner, banner: "synthetic-banner")
    await editor.succeed()
    let model = ProfileEditorModel(owner: owner, username: "owner", editor: editor)
    await model.load()
    model.fields.name = "First edit"
    // Pictures stay editable while text is being edited.
    #expect(model.canEditImages && model.hasUnsavedChanges)
    await model.save()
    #expect(model.canEditFields && model.canEditImages && !model.canSave)
    model.fields.bio = "Second edit"
    #expect(model.canSave && model.canEditImages)
    await model.save()
    #expect(model.fields.name == "First edit" && model.fields.bio == "Second edit")
    // Saving a picture keeps text that is still unsaved.
    model.fields.location = "Unsaved place"
    await model.saveImage(.removeBanner)
    #expect(model.canEditFields && model.canEditImages && model.baseline?.banner == "")
    #expect(model.fields.location == "Unsaved place" && model.canSave)
    #expect(await editor.saves == 2)
    #expect(await editor.imageSaves == 1)
  }
  @Test func invalidFieldsAndReloadNeverDiscardUnsentEditsOrDispatch() async {
    let editor = Editor(owner: owner)
    let model = ProfileEditorModel(owner: owner, username: "owner", editor: editor)
    await model.load()
    #expect(model.phase == .ready && !model.canSave && !model.hasUnsavedChanges)
    model.fields.name = ""
    await model.save()
    #expect(!model.canSave && model.hasUnsavedChanges)
    model.fields.name = "Edited"
    await model.load()
    #expect(model.fields.name == "Edited" && model.canSave)
    #expect(await editor.saves == 0)
    model.fields.name = "Original"
    #expect(!model.hasUnsavedChanges)
    model.fields.website = "not a website"
    #expect(model.hasUnsavedChanges && !model.canSave)
  }
  @Test func interruptedSaveReopensAsPendingAndOnlyExplicitReadCanClearIt() async {
    let editor = Editor(owner: owner)
    let model = ProfileEditorModel(owner: owner, username: "owner", editor: editor)
    await model.load()
    model.fields.bio = "Wanted"
    await model.save()
    #expect(model.phase == .uncertain && !model.canSave)
    #expect(!model.hasUnsavedChanges)
    await model.save()
    let reopened = ProfileEditorModel(owner: owner, username: "owner", editor: editor)
    await reopened.load()
    #expect(reopened.phase == .uncertain && reopened.fields.bio == "Wanted")
    await reopened.useCurrent()
    #expect(reopened.phase == .ready && reopened.fields.bio == "Before" && !reopened.canSave)
    #expect(await editor.saves == 1)
    #expect(await editor.resolutions == 1)
  }
  @Test func aReplacementSessionCannotReadOrResolveTheOldEditorsIntent() async {
    let editor = Editor(owner: owner)
    let replacement = AccountRef(id: owner.id, sessionGeneration: 2)
    let model = ProfileEditorModel(owner: replacement, username: "owner", editor: editor)
    await model.load()
    #expect(model.phase == .unavailable && model.baseline == nil && !model.canSave)
    await model.save()
    #expect(await editor.saves == 0)
  }
  @Test func removingABannerKeepsUnsentTextAndBlocksAnotherUnknownAttempt() async throws {
    let editor = Editor(owner: owner, banner: "synthetic-banner")
    let model = ProfileEditorModel(owner: owner, username: "owner", editor: editor)
    await model.load()
    #expect(model.canRemoveBanner)
    // Text still being edited does not hold back the picture, and stays as typed.
    model.fields.bio = "Unsent text"
    #expect(model.canRemoveBanner)
    await model.saveImage(.removeBanner)
    #expect(model.phase == .uncertain && !model.canRemoveBanner)
    #expect(model.fields.bio == "Unsent text")
    await model.saveImage(.removeBanner)
    #expect(await editor.imageSaves == 1)
    #expect(try await editor.pending(owner: owner)?.action == .removeBanner)
  }

  @Test(arguments: [
    ("Self", "Only you"), ("self", "Only you"), ("MutualFollow", "You follow each other"),
    ("Followers", "Your followers"), ("Following", "People you follow"), ("Public", "Public"),
    ("SYNTHETIC-future", "SYNTHETIC-future"),
  ])
  func birthDateAudiencesUseInterfaceLabelsAndKeepUnknownValues(_ value: String, _ label: String) {
    #expect(BirthdateVisibilityLabel.text(value) == label)
  }
}
