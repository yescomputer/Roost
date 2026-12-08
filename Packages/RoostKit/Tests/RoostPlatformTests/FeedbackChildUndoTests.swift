import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import Testing

@testable import RoostUI

@MainActor @Suite(.serialized) struct FeedbackChildUndoTests {
  @Test(arguments: ["module", "replaced", "refresh", "alias"])
  func childUndoRestoresExactAppearance(_ replacement: String) async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let initial = try await s.seedFeedback()
    let query = initial.binding.query
    let tree = try PostActionsTestSystem.feedbackTree()
    let target = TimelineModuleItem(
      id: "target-child",
      content: .post(.present(.init(postID: "SYNTHETIC-post")), repost: nil), feedback: tree)
    let sibling = TimelineModuleItem(
      id: "survivor-child",
      content: .post(.present(.init(postID: "SYNTHETIC-other")), repost: nil))
    func replace(
      _ content: TimelineEntryContent, direction: LoadDirection = .prepend,
      binding: TimelineBinding? = nil
    ) async throws {
      let ticket = try await s.store.begin(direction, binding: binding ?? initial.binding)
      let entry = TimelineEntry(
        id: .init(query: query, entryID: "target"),
        sortIndex: "9", content: content)
      try await s.store.commit(
        NormalizedBatch(
          entities: EntityDelta(),
          patch: TimelinePatch(
            query: query, direction: direction,
            instructions: direction == .refresh ? [.add([entry])] : [.replace("target", entry)]),
          issues: []),
        ticket: ticket,
        lease: RequestLease(
          credential: CredentialRef(
            account: s.base.owner,
            audience: .xWeb, mode: .cookie, revision: 1), queryGeneration: ticket.generation))
    }
    try await replace(.module([target, sibling]))
    let generation = try await s.store.snapshot(initial.binding).state.generation
    let position = FeedbackPosition(
      binding: initial.binding, generation: generation,
      entryID: "target", childID: target.id)
    let source = LiveTimelineFeedback(context: s.context, store: s.store)
    var alias: FeedbackPosition?
    if replacement == "alias" {
      let other = try await s.seedFeedback()
      try await replace(.module([target, sibling]), binding: other.binding)
      alias = FeedbackPosition(
        binding: other.binding, generation: other.generation,
        entryID: "target", childID: target.id)
      _ = await source.state(alias!)
    }
    let model = TimelineFeedbackModel(source: source, owner: s.base.owner)
    await model.perform(position, key: "root")
    if replacement == "replaced" {
      try await replace(.item(sibling.content))
    } else {
      try await replace(
        .module([sibling]), direction: replacement == "refresh" ? .refresh : .prepend)
    }
    if let alias { try await replace(.module([sibling]), binding: alias.binding) }
    let before = try await s.store.snapshot(initial.binding)
    #expect(
      model.orphaned(
        query: query, generation: before.state.generation,
        entries: before.state.entries
      ).contains { $0.position == position })
    await model.perform(position, undo: true)
    let after = try await s.store.snapshot(initial.binding)
    #expect(model.states[position]?.result?.outcome == .confirmed(.ack))
    #expect(model.states[position]?.restored == (replacement == "module" || replacement == "alias"))
    if replacement == "module" || replacement == "alias" {
      guard
        case .module(let items) = after.state.entries.first(where: { $0.id.entryID == "target" })?
          .content
      else {
        Issue.record("Module missing after undo")
        return
      }
      #expect(items == [target, sibling])
    }
    if let alias {
      #expect(await source.state(alias)?.restored == true)
      let other = try await s.store.snapshot(alias.binding)
      guard
        case .module(let items) = other.state.entries.first(where: { $0.id.entryID == "target" })?
          .content
      else {
        Issue.record("Other window's module missing")
        return
      }
      #expect(items == [target, sibling])
    }
    #expect(await s.transport.writes == 2)
  }
}
