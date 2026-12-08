import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform

private actor InteractionReadSource: TimelineDataSource {
  var value: FieldInput<Bool> = .value(true)
  func set(_ value: FieldInput<Bool>) { self.value = value }
  func fetch(_ ticket: TimelineLoadTicket) -> TimelineReadDelivery {
    let post = PostIdentity(postID: ticket.binding.query.owner ?? "post")
    var entities = EntityDelta()
    entities.posts = [PostPatch(id: post)]
    entities.postViewers = [
      PostViewerPatch(
        account: ticket.binding.account.id, post: post,
        fields: [.liked: value])
    ]
    let entry = TimelineEntry(
      id: EntryIdentity(query: ticket.binding.query, entryID: "post"),
      sortIndex: "1", content: .item(.post(.present(post), repost: nil)))
    return TimelineReadDelivery(
      batch: NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: ticket.binding.query, direction: .refresh, instructions: [.add([entry])]),
        issues: []),
      lease: RequestLease(
        credential: CredentialRef(
          account: ticket.binding.account,
          audience: .xWeb, mode: .cookie, revision: 1), queryGeneration: ticket.generation),
      receivedAt: Date())
  }
  func validate(_ lease: RequestLease) {}
}
struct InteractionReadTests {
  @Test func freshReadMustStateTheFlagAndCannotInheritAnOldCachedBoolean() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: AccountID(userID: "retry-reader"), sessionGeneration: 1)
    let target = PostInteractionTarget(
      owner: owner, post: PostIdentity(postID: "post"), action: .like)
    let source = InteractionReadSource()
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root), source: source)
    let binding = try await reader.open(
      slotID: UUID(),
      query: QueryIdentity(
        account: owner.id,
        timeline: .post, owner: "post"), account: owner)
    _ = try await reader.load(.refresh, binding: binding)
    #expect(try await reader.snapshot(binding).posts[target.post]?.viewer.fields[.liked] == true)
    await source.set(.missing)
    await #expect(throws: InteractionReadError.unstated) {
      try await reader.postInteractionState(target)
    }
    #expect(try await reader.snapshot(binding).posts[target.post]?.viewer.fields[.liked] == true)
    await source.set(.null)
    await #expect(throws: InteractionReadError.unstated) {
      try await reader.postInteractionState(target)
    }
    await source.set(.value(false))
    #expect(try await reader.postInteractionState(target) == false)
    await reader.close(binding)
  }
}
