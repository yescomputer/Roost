import Foundation
import RoostDomain

private struct ComposerSendIntent: Equatable {
  let id: UUID
  let target: DraftTarget
  let text: String
  let attachments: [DraftAttachment]
  let poll: DraftPoll?
  let options: DraftPostOptions
  let videoSource: DraftVideoSource?
  init(_ model: ComposerModel) {
    id = model.draft.id
    target = model.target
    text = model.text
    attachments = model.attachments
    poll = model.poll
    options = model.options
    videoSource = model.videoSource
  }
  init(_ draft: Draft, text: String) {
    id = draft.id
    target = draft.target
    self.text = text
    attachments = draft.attachments
    poll = draft.poll
    options = draft.options
    videoSource = draft.videoSource
  }
}

extension ComposerModel {
  func requestPost(after delay: PostSendDelay, confirmed: @escaping @MainActor () -> Void) {
    guard canPost, !sendDelay.locksEditing else { return }
    if delay == .off {
      Task { if await post() { confirmed() } }
      return
    }
    let intent = ComposerSendIntent(self)
    sendDelay.start(
      owner: owner, delay: delay,
      prepare: { [weak self] in
        guard let self, self.canPost, ComposerSendIntent(self) == intent else { return false }
        return await self.save()
      },
      valid: { [weak self] in
        guard let self else { return false }
        return self.canPost && !self.edited && ComposerSendIntent(self) == intent
      },
      send: { [weak self] in
        guard let self else { return }
        if await self.post(), self.sendDelay.owns(self.owner) { confirmed() }
      })
  }
}

extension ThreadComposerModel {
  var allowsSendDelay: Bool { group.confirmed.isEmpty && canEdit }
  func requestStart(after delay: PostSendDelay) {
    guard canPublish, !sendDelay.locksEditing else { return }
    // Only a wholly unsent group has one delay. A confirmed prefix cannot be retracted.
    if delay == .off || !allowsSendDelay {
      Task { await start() }
      return
    }
    let intent = group.items.map { ComposerSendIntent($0, text: text(for: $0.id)) }
    var prepared: ThreadDraft?
    sendDelay.start(
      owner: owner, delay: delay,
      prepare: { [weak self] in
        guard let self, self.canPublish, await self.saveTextChanges(), self.textEdits.isEmpty,
          self.group.items.map({ ComposerSendIntent($0, text: $0.text) }) == intent
        else { return false }
        prepared = self.group
        return true
      },
      valid: { [weak self] in
        guard let self else { return false }
        return self.canPublish && self.group == prepared && self.textEdits.isEmpty
      }, send: { [weak self] in await self?.start() })
  }
}
