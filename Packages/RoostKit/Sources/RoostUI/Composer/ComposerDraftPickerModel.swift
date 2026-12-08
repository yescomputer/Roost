import Foundation
import Observation
import RoostDomain
import RoostIdentity

enum ComposerDraftSelection: Sendable, Equatable {
  case local(Draft)
  case remote(UnsentPost)
}

/// Account-scoped picker over local and remote X drafts. Opening or cancelling never mutates the
/// active draft; selecting a different draft auto-saves unsaved non-empty local edits first and
/// switches only if the save succeeds with no newer edits, no active send/import/media-edit lock
/// and an unchanged account/session. Remote load failures leave local drafts usable.
@MainActor @Observable final class ComposerDraftPickerModel: Identifiable {
  let id = UUID()
  let owner: AccountRef
  let hasRemote: Bool
  private(set) var local: [Draft] = []
  private(set) var remote: [UnsentPost] = []
  private(set) var localLoading = false
  private(set) var remoteLoading = false
  private(set) var localFailed = false
  private(set) var remoteFailed = false
  private(set) var unreadable = false
  private(set) var selecting = false
  private(set) var selectingChoice: ComposerDraftSelection?
  private(set) var switchFailed = false
  private(set) var selected: ComposerDraftSelection?
  @ObservationIgnored private let composer: ComposerModel
  @ObservationIgnored private let drafts: any DraftStoring
  @ObservationIgnored private let readRemote: (@Sendable () async throws -> [UnsentPost])?
  @ObservationIgnored private var active = true
  @ObservationIgnored private var generation = UUID()
  init(
    composer: ComposerModel, drafts: any DraftStoring,
    readRemote: (@Sendable () async throws -> [UnsentPost])? = nil
  ) {
    self.composer = composer
    self.drafts = drafts
    self.readRemote = readRemote
    owner = composer.owner
    hasRemote = readRemote != nil
  }
  private func accepts(_ ticket: UUID) -> Bool {
    active && generation == ticket && !Task.isCancelled
  }
  func stop() {
    active = false
    generation = UUID()
    selecting = false
    selectingChoice = nil
    localLoading = false
    remoteLoading = false
  }
  func load() async {
    guard active, !selecting, !localLoading, !remoteLoading else { return }
    let ticket = UUID()
    generation = ticket
    async let localWork: Void = loadLocal(ticket)
    async let remoteWork: Void = loadRemote(ticket)
    _ = await (localWork, remoteWork)
  }
  private func loadLocal(_ ticket: UUID) async {
    guard accepts(ticket) else { return }
    localLoading = true
    localFailed = false
    defer { if active && generation == ticket { localLoading = false } }
    do {
      let batch = try await drafts.drafts(owner: owner)
      guard accepts(ticket) else { return }
      local = batch.drafts.filter {
        $0.owner == owner.id && $0.threadID == nil && $0.unsent?.auxiliary != true
      }
      unreadable = !batch.unreadable.isEmpty
    } catch { if accepts(ticket) { localFailed = true } }
  }
  private func loadRemote(_ ticket: UUID) async {
    guard let readRemote, accepts(ticket) else { return }
    remoteLoading = true
    remoteFailed = false
    defer { if active && generation == ticket { remoteLoading = false } }
    do {
      let rows = try await readRemote()
      try await drafts.validateOwner(owner)
      guard accepts(ticket) else { return }
      remote = rows.filter { $0.kind == .draft }
    } catch { if accepts(ticket) { remoteFailed = true } }
  }
  /// True closes the picker. Selecting the current draft leaves `selected` nil (no replacement).
  func select(_ choice: ComposerDraftSelection) async -> Bool {
    guard active, !selecting, composer.canSwitchDrafts else { return false }
    if case .local(let draft) = choice, draft.id == composer.draft.id, draft.owner == owner.id {
      return true
    }
    let ticket = generation
    selecting = true
    selectingChoice = choice
    switchFailed = false
    defer {
      if active && generation == ticket {
        selecting = false
        selectingChoice = nil
      }
    }
    do {
      switch choice {
      case .local(let draft):
        guard draft.owner == owner.id, local.contains(where: { $0.id == draft.id }) else {
          throw DraftError.notFound
        }
      case .remote(let post):
        guard post.kind == .draft, remote.contains(where: { $0.id == post.id }) else {
          throw DraftError.notFound
        }
      }
      guard await composer.prepareForDraftSwitch(), accepts(ticket) else {
        throw DraftError.changed
      }
      let destination: ComposerDraftSelection
      switch choice {
      case .local(let draft):
        // The one draft is read again (the switch's own save may have touched it), not every
        // saved draft.
        guard let current = try await drafts.draft(draft.id, owner: owner),
          current.owner == owner.id, current.unsent?.auxiliary != true
        else { throw DraftError.notFound }
        destination = .local(current)
      case .remote: destination = choice
      }
      try await drafts.validateOwner(owner)
      guard accepts(ticket), composer.canLeaveForDraftSwitch else { throw DraftError.changed }
      selected = destination
      return true
    } catch {
      if accepts(ticket) { switchFailed = true }
      return false
    }
  }
}
