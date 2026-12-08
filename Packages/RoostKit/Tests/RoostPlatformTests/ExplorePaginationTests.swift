import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct ExplorePaginationTests {
  @Test(
    arguments: ["explore", "segment", "story-top", "story-latest", "connect"],
    [
      "missing", "null", "empty", "normal", "repeated", "cycle", "terminal", "ads-only-next",
      "bad-item-next", "window-reload",
    ])
  func everyDiscoverySurfaceUsesItsOwnOpaqueCursorAndBoundedPaging(
    _ surface: String, _ variant: String
  ) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let opaque = "SYNTHETIC cursor +/=&字:?%"
    var cursor = ProfileTimelineWire.cursor(variant == "empty" ? "" : opaque)
    if variant == "null", var root = cursor.objectValue, var content = root["content"]?.objectValue
    {
      content["value"] = .null
      root["content"] = .object(content)
      cursor = .object(root)
    }
    var entries: [JSONValue] = []
    if variant != "missing" { entries.append(cursor) }
    if variant == "ads-only-next" {
      entries.insert(
        .object([
          "entryId": .string("SYNTHETIC-ad"), "promotedMetadata": .object([:]),
          "content": .object([:]),
        ]), at: 0)
    } else if variant == "bad-item-next" {
      entries.insert(
        .object([
          "entryId": .string("SYNTHETIC-bad"),
          "content": .object(["entryType": .string("TimelineTimelineItem"), "itemContent": .null]),
        ]), at: 0)
    } else if variant == "window-reload" {
      let post = ProfileTimelineWire.tweet("SYNTHETIC-entity", author: "SYNTHETIC-author")
      entries =
        (0..<400).map { ProfileTimelineWire.entry(String(1000 - $0), tweet: post) } + [cursor]
    }
    let first = try await s.readSurface(surface, entries: entries, terminal: variant == "terminal")
    let unpaged = surface == "connect"
    if unpaged || ["missing", "null", "empty", "terminal"].contains(variant) {
      #expect(first.state.cursors[.bottom] == nil || first.state.loads[.append] == .exhausted)
    } else if variant != "window-reload" {
      #expect(first.state.cursors[.bottom]?.token == opaque)
      #expect(
        first.state.cursors[.bottom]?.context
          == ScopedDirectoryNormalizer.cursorContext(first.binding.query))
    }
    if variant == "window-reload" { #expect(first.state.entries.count <= 300) }
    guard !unpaged,
      ["normal", "repeated", "cycle", "ads-only-next", "bad-item-next"].contains(variant)
    else { return }
    let source = LiveTimelineDataSource(context: s.context, catalog: ReviewedTimelineCatalog())
    let next = variant == "normal" ? "SYNTHETIC next +/=" : opaque
    let timeline = ExploreTestSystem.timeline([ProfileTimelineWire.cursor(next)])
    await s.transport.route("ExplorePage", to: ExploreTestSystem.overview(timeline))
    await s.transport.route(
      "GenericTimelineById",
      to: .object(["data": .object(["timeline": .object(["timeline": timeline])])]))
    let ticket = try await s.store.begin(.append, binding: first.binding)
    #expect(ticket.cursor?.token == opaque)
    let delivery = try await source.fetch(ticket)
    try await source.validate(delivery.lease)
    try await s.store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
    await source.release(delivery.lease)
    let last = try await s.store.snapshot(first.binding)
    #expect(last.state.entries.count <= 300)
    if next == opaque { #expect(last.state.loads[.append] == .exhausted) }
    let request = try #require(await s.transport.requests.last)
    let url = try #require(request.url)
    let variables = try #require(
      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first {
        $0.name == "variables"
      }?.value)
    #expect(try JSONValue.parse(Data(variables.utf8)).at(["cursor"]) == .string(opaque))
  }
  /// A segment or story timeline names its own timeline ID, which is read directly; X answers a
  /// retired one itself, without the directory or story being read first.
  @Test(arguments: ["segment", "story-top", "story-latest"])
  func exploreTimelinesAreReadDirectlyByTheirTimelineID(_ surface: String) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    await s.transport.route(
      "ExplorePage", to: ExploreTestSystem.overview(ExploreTestSystem.timeline([])))
    await s.transport.route("AiTrendByRestId", to: ExploreTestSystem.story)
    let real = s.query(surface)
    let query = QueryIdentity(
      account: real.account, timeline: real.timeline, owner: real.owner,
      child: "SYNTHETIC-retired-target")
    let binding = try await s.store.bind(slotID: UUID(), query: query, account: s.base.owner)
    let ticket = try await s.store.begin(.refresh, binding: binding)
    let source = LiveTimelineDataSource(context: s.context, catalog: ReviewedTimelineCatalog())
    await #expect(throws: (any Error).self) { try await source.fetch(ticket) }
    #expect(
      await s.transport.requests.map { $0.url?.lastPathComponent } == ["GenericTimelineById"])
  }
}
