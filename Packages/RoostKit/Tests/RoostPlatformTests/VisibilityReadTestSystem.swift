import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import Testing

@testable import RoostUI

/// Only HTTP is substituted. Lease capture, scheduling, fresh-read separation,
/// normalization, entity merging and every execution gate are production components.
@MainActor struct VisibilityReadTestSystem {
  let base: UnsentTestSystem
  let transport: VisibilityReadTransport
  let store: TimelineStore
  let reader: TimelineReader
  let binding: TimelineBinding
  let post = PostIdentity(postID: "SYNTHETIC-original")
  var validator: MediaAccessValidator {
    MediaAccessValidator(
      store: store, settings: { _ in nil },
      validateOwner: { [base] in try await base.accounts.validateImageAccess($0) },
      readVisibility: { [reader] in try await reader.readVisibility(post: $0, owner: $1) })
  }
  static func make(known: Bool = false, repost: Bool = false) async throws -> Self {
    let base = try await UnsentTestSystem.make()
    let transport = VisibilityReadTransport()
    let material = PostActionTestMaterial(.none)
    let context = LiveRequestContext(
      service: base.accounts,
      pipeline: RequestPipeline(
        transport: transport, scheduler: try RequestScheduler(maximumRequests: 100)),
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
    let store = TimelineStore(observations: context.observations)
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: base.root),
      source: LiveTimelineDataSource(context: context, catalog: ReviewedTimelineCatalog()),
      permissionSource: LiveTimelineDataSource(
        context: context, catalog: DownloadPermissionCatalog()))
    let binding = try await reader.open(
      slotID: UUID(),
      query: QueryIdentity(
        account: base.owner.id, timeline: .post,
        owner: repost ? "SYNTHETIC-event" : "SYNTHETIC-original"), account: base.owner)
    let s = Self(base: base, transport: transport, store: store, reader: reader, binding: binding)
    let original = Self.complete()
    if known {
      await transport.enqueue([original])
    } else if repost {
      await transport.enqueue([
        ProfileTimelineWire.tweet(
          "SYNTHETIC-event", author: "SYNTHETIC-actor", original: original, partial: true)
      ])
    } else {
      var second = try #require(original.objectValue)
      second["core"] = nil
      var legacy = try #require(second["legacy"]?.objectValue)
      legacy["user_id_str"] = nil
      second["legacy"] = .object(legacy)
      await transport.enqueue([
        ProfileTimelineWire.tweet(
          "SYNTHETIC-original", author: "SYNTHETIC-author", media: true, partial: true),
        .object(second),
      ])
    }
    _ = try await reader.load(.refresh, binding: binding)
    if !known && !repost { _ = try await reader.load(.refresh, binding: binding) }
    return s
  }
  static func complete(_ id: String = "SYNTHETIC-original") -> JSONValue {
    ProfileTimelineWire.tweet(id, author: "SYNTHETIC-author", media: true)
  }
  static func answer(_ kind: String, repost: Bool = false) -> JSONValue {
    let id = repost ? "SYNTHETIC-event" : "SYNTHETIC-original"
    let full = ProfileTimelineWire.tweet(
      id, author: "SYNTHETIC-author", original: repost ? complete() : nil, media: true)
    switch kind {
    case "restricted": return ProfileTimelineWire.restricted(full)
    case "unknown":
      return ProfileTimelineWire.tweet(id, author: "SYNTHETIC-author", partial: true)
    case "wrong-post": return complete("SYNTHETIC-wrong")
    case "quoted-only":
      return ProfileTimelineWire.tweet(
        "SYNTHETIC-parent", author: "SYNTHETIC-author", quote: full)
    default: return full
    }
  }
  func row() async throws -> PostRowModel {
    let rows = try await TimelineProjector().project(reader.snapshot(binding))
    return try #require(
      rows.flatMap(\.children).compactMap {
        if case .post(let post) = $0.content { post } else { nil }
      }.first)
  }
}

actor VisibilityReadTransport: HTTPTransport {
  var requests: [URLRequest] = []
  var maximumInFlight = 0
  private var inFlight = 0
  private var pages: [JSONValue] = []
  private var failure = false
  private var afterRead: @Sendable (Int) async throws -> Void = { _ in }
  func enqueue(_ values: [JSONValue]) { pages += values }
  func fail(_ value: Bool) { failure = value }
  func onRead(_ body: @escaping @Sendable (Int) async throws -> Void) { afterRead = body }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    requests.append(request)
    inFlight += 1
    maximumInFlight = max(maximumInFlight, inFlight)
    defer { inFlight -= 1 }
    let fails = failure
    let page = pages.isEmpty ? nil : pages.removeFirst()
    try await afterRead(requests.count)
    if fails { throw URLError(.timedOut) }
    let url = try #require(request.url)
    let variables = try #require(
      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
        .first { $0.name == "variables" }?.value)
    let id = try #require(
      try JSONValue.parse(Data(variables.utf8)).at(["focalTweetId"])?.stringValue)
    let result = try #require(page)
    return NetworkResponse(
      url: url, status: 200,
      body: try JSONEncoder().encode(PostActionsTestTransport.detail(result, id: id)))
  }
}

actor VisibilityFiles: FileDownloading {
  var calls = 0
  func download(_ url: URL, to destination: URL, maximumBytes: Int64) async throws -> DownloadedFile
  {
    calls += 1
    let data = Data(
      base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
    )!
    try data.write(to: destination)
    return DownloadedFile(url: destination, byteCount: Int64(data.count), contentType: "image/png")
  }
}
