import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

@MainActor @Observable
public final class ProfileEditorModel {
  public enum Phase: Sendable {
    case loading, ready, saving, saved, unavailable, changed, uncertain
    /// A save that never reached X: the form stays editable and Save can run again.
    case notSaved
  }
  public private(set) var phase: Phase = .loading
  public private(set) var baseline: OwnProfileSnapshot?
  public var fields = OwnProfileFields(name: "", bio: "", location: "", website: "")
  public private(set) var cacheSaved = true
  public let owner: AccountRef
  private let username: String
  private let editor: any OwnProfileEditing
  private var generation: UInt64 = 0
  public init(owner: AccountRef, username: String, editor: any OwnProfileEditing) {
    self.owner = owner
    self.username = username
    self.editor = editor
  }
  public var canSave: Bool {
    canEditFields && hasUnsavedChanges
      && ProfileEditValidation.valid(fields)
  }
  public var canEditFields: Bool { phase == .ready || phase == .saved || phase == .notSaved }
  /// Invalid edits also need protection; save eligibility is not a dirty-state check.
  public var hasUnsavedChanges: Bool {
    // An uncertain write already has a durable receipt. Closing does not discard that intent.
    phase != .uncertain && baseline.map { fields != $0.fields } == true
  }
  public var avatarAvailable: Bool { editor.imagesAvailable }
  public var bannerAvailable: Bool { editor.bannerAvailable }
  public var canRemoveBanner: Bool {
    canEditImages && editor.removeBannerAvailable && baseline?.banner.isEmpty == false
  }
  public func canEditImages(_ slot: ProfileImageSlot) -> Bool {
    canEditImages && (slot == .avatar ? avatarAvailable : bannerAvailable)
  }
  public var busy: Bool { phase == .saving || phase == .loading }
  /// Pictures save on their own, whatever text is still being edited; the text stays as typed.
  public var canEditImages: Bool {
    canEditFields
      && (editor.imagesAvailable || editor.bannerAvailable || editor.removeBannerAvailable)
  }
  public func load() async {
    guard phase != .saving else { return }
    let previous = baseline
    let edited = fields
    generation += 1
    let token = generation
    phase = .loading
    do {
      let pending = try await editor.pending(owner: owner)
      let fresh = try await editor.read(username: username, owner: owner)
      guard generation == token, !Task.isCancelled else { return }
      baseline = fresh
      fields = pending?.fields ?? (previous?.matchesBaseline(fresh) == true ? edited : fresh.fields)
      phase = pending == nil ? .ready : .uncertain
    } catch {
      guard generation == token, !Task.isCancelled else { return }
      phase = .unavailable
    }
  }
  public func save() async {
    guard canSave, let baseline else { return }
    let desired = fields
    phase = .saving
    do {
      let result = try await editor.save(desired, baseline: baseline)
      self.baseline = result.snapshot
      fields = result.snapshot.fields
      cacheSaved = result.cacheSaved
      phase = .saved
    } catch ProfileEditingError.changed {
      phase = .changed
    } catch {
      let pending = try? await editor.pending(owner: owner)
      phase = pending != nil ? .uncertain : .notSaved
    }
  }
  public func useCurrent() async {
    guard phase == .uncertain else { return }
    phase = .loading
    do {
      let fresh = try await editor.useCurrent(username: username, owner: owner)
      guard !Task.isCancelled else { return }
      baseline = fresh
      fields = fresh.fields
      phase = .ready
    } catch { phase = .uncertain }
  }
  public func saveImage(_ change: ProfileImageChange) async {
    let allowed: Bool
    switch change {
    case .photo(let slot, _): allowed = canEditImages(slot)
    case .removeBanner: allowed = canRemoveBanner
    }
    guard allowed, let baseline else { return }
    let edited = fields
    let textEdited = edited != baseline.fields
    phase = .saving
    do {
      let result = try await editor.saveImage(change, baseline: baseline)
      self.baseline = result.snapshot
      // Unsaved text stays in the form; only the saved picture changed the baseline.
      fields = textEdited ? edited : result.snapshot.fields
      cacheSaved = result.cacheSaved
      phase = .saved
    } catch ProfileEditingError.changed { phase = .changed } catch {
      let pending = try? await editor.pending(owner: owner)
      phase = pending != nil ? .uncertain : .notSaved
    }
  }
}
