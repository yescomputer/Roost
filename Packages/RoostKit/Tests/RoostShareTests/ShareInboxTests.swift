import Foundation
import Testing
import UniformTypeIdentifiers

@testable import RoostShare

private let pixel = Data(
  base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
)!

private func temporaryDirectory(_ name: String = UUID().uuidString) throws -> URL {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent(
    "RoostShareTests-" + name, isDirectory: true)
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  return url
}

private func file(_ name: String, in directory: URL, data: Data = pixel) throws -> URL {
  let url = directory.appendingPathComponent(name)
  try data.write(to: url)
  return url
}

struct ShareInboxTests {
  @Test func appGroupResolutionPrefersSideloadingThenInfoPlistThenHostBundleFallback() {
    #expect(
      ShareInbox.resolvedAppGroupIdentifier(
        infoDictionary: [
          "ALTAppGroups": ["group.com.sideload.roost.TEAM123"],
          "RoostAppGroupIdentifier": "group.yes.computer.roost",
        ],
        bundleIdentifier: "yes.computer.roost.RoostShareExtension")
        == "group.com.sideload.roost.TEAM123")
    // When multiple ALTAppGroups exist in either order, match the re-signed Roost group deterministically.
    #expect(
      ShareInbox.resolvedAppGroupIdentifier(
        infoDictionary: [
          "ALTAppGroups": ["group.other.app.TEAM123", "group.yes.computer.roost.TEAM123"],
          "RoostAppGroupIdentifier": "group.yes.computer.roost",
        ],
        bundleIdentifier: "yes.computer.roost")
        == "group.yes.computer.roost.TEAM123")
    #expect(
      ShareInbox.resolvedAppGroupIdentifier(
        infoDictionary: [
          "ALTAppGroups": ["group.yes.computer.roost.TEAM123", "group.other.app.TEAM123"],
          "RoostAppGroupIdentifier": "group.yes.computer.roost",
        ],
        bundleIdentifier: "yes.computer.roost.RoostShareExtension")
        == "group.yes.computer.roost.TEAM123")
    // Nested sub-groups (e.g. widgets) sharing the base prefix must not make Team-ID matching ambiguous.
    #expect(
      ShareInbox.resolvedAppGroupIdentifier(
        infoDictionary: [
          "ALTAppGroups": [
            "group.com.example.inbox.TEAM", "group.com.example.inbox.widgets.TEAM",
          ],
          "RoostAppGroupIdentifier": "group.com.example.inbox",
        ],
        bundleIdentifier: "com.example.inbox")
        == "group.com.example.inbox.TEAM")
    #expect(
      ShareInbox.resolvedAppGroupIdentifier(
        infoDictionary: [
          "ALTAppGroups": [
            "group.com.example.inbox.widgets.TEAM", "group.com.example.inbox.TEAM",
          ],
          "RoostAppGroupIdentifier": "group.com.example.inbox",
        ],
        bundleIdentifier: "com.example.inbox.RoostShareExtension")
        == "group.com.example.inbox.TEAM")
    // Ambiguous unrelated ALTAppGroups must not pick an arbitrary group.
    #expect(
      ShareInbox.resolvedAppGroupIdentifier(
        infoDictionary: [
          "ALTAppGroups": ["group.unrelated.one", "group.unrelated.two"],
          "RoostAppGroupIdentifier": "group.yes.computer.roost",
        ],
        bundleIdentifier: "yes.computer.roost")
        == "group.yes.computer.roost")
    // Re-signing tools that change CFBundleIdentifier without writing ALTAppGroups still get host-derived candidate.
    #expect(
      ShareInbox.candidateAppGroupIdentifiers(
        infoDictionary: ["RoostAppGroupIdentifier": "group.yes.computer.roost"],
        bundleIdentifier: "com.resigner.roost.RoostShareExtension")
        == ["group.yes.computer.roost", "group.com.resigner.roost"])
    #expect(
      ShareInbox.resolvedAppGroupIdentifier(
        infoDictionary: ["RoostAppGroupIdentifier": "$(ROOST_APP_GROUP)"],
        bundleIdentifier: "com.fork.roost.RoostShareExtension")
        == "group.com.fork.roost")
    #expect(
      ShareInbox.resolvedAppGroupIdentifier(
        infoDictionary: nil, bundleIdentifier: "com.fork.roost")
        == "group.com.fork.roost")
    #expect(
      ShareInbox.resolvedAppGroupIdentifier(infoDictionary: nil, bundleIdentifier: nil)
        == "group.yes.computer.roost")
  }

  #if os(iOS)
    #if targetEnvironment(simulator)
      @Test(.disabled("Requires physical iOS file protection attributes; Simulator omits the key"))
    #else
      @Test
    #endif
    func stagedAndCommittedSharesKeepProtectionWithoutChangingTheSource() throws {
      let container = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: container) }
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.none], ofItemAtPath: container.path)
      let source = try file("source.png", in: container)
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.none], ofItemAtPath: source.path)
      let inbox = ShareInbox(container: container)
      let stage = try inbox.stage()
      let attachment = try inbox.copy(
        source, typeIdentifier: UTType.png.identifier, index: 0, into: stage)
      let item = try inbox.commit(
        stage, text: "synthetic share", link: nil, attachments: [attachment])
      let copied = try inbox.fileURL(for: attachment, of: item)
      for path in [
        inbox.root, copied.deletingLastPathComponent(), copied,
        copied.deletingLastPathComponent().appendingPathComponent(ShareInbox.manifestName),
      ] {
        #expect(
          try FileManager.default.attributesOfItem(atPath: path.path)[.protectionKey]
            as? String == FileProtectionType.completeUntilFirstUserAuthentication.rawValue)
      }
      #expect(
        try FileManager.default.attributesOfItem(atPath: source.path)[.protectionKey]
          as? String == FileProtectionType.none.rawValue)
      #expect(try Data(contentsOf: source) == pixel)
      #expect(try Data(contentsOf: copied) == pixel)
    }
  #endif

  /// Staging directories age by their real modification time, so this is the real time.
  private let now = Date()

  @Test func selectingReceiptsDoesNotReadOrCleanUnselectedEntries() throws {
    let container = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: container) }
    let inbox = ShareInbox(container: container)
    let mine = try inbox.commit(try inbox.stage(), text: "Mine", link: nil, attachments: [])
    let other = try inbox.commit(try inbox.stage(), text: "Other", link: nil, attachments: [])
    let damaged = inbox.root.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: damaged, withIntermediateDirectories: true)
    let stale = try inbox.stage()
    let later = now.addingTimeInterval(ShareInbox.stagingLifetime + 60)
    #expect(inbox.pending(now: later, only: []).items.isEmpty)
    #expect(
      inbox.pending(now: later, only: [mine.id])
        == SharedItemBatch(items: [mine], unsupported: [], discarded: 0))
    #expect(FileManager.default.fileExists(atPath: damaged.path))
    #expect(FileManager.default.fileExists(atPath: stale.directory.path))
    try inbox.remove(mine.id)
    let all = inbox.pending(now: later)
    #expect(all.items == [other] && all.discarded == 1)
    #expect(!FileManager.default.fileExists(atPath: damaged.path))
    #expect(!FileManager.default.fileExists(atPath: stale.directory.path))
  }

  @Test func test_PLATFORM_03_aCommittedShareIsReadWholeAndAnUnfinishedOneNeverAppears()
    throws
  {
    let container = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: container) }
    let sources = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: sources) }
    let inbox = ShareInbox(container: container)

    let staging = try inbox.stage()
    let attachment = try inbox.copy(
      try file("Photo.PNG", in: sources), typeIdentifier: UTType.png.identifier, index: 0,
      into: staging)
    #expect(
      attachment
        == SharedAttachment(
          fileName: "attachment-0.png", typeIdentifier: "public.png", byteCount: pixel.count))
    // The app sees nothing until the entry is committed.
    #expect(inbox.pending(now: now).items.isEmpty)
    let item = try inbox.commit(
      staging, text: "分享 shared", link: URL(string: "https://example.com/a?b=1"),
      attachments: [attachment], now: now)

    let unfinished = try inbox.stage()
    _ = try inbox.copy(
      try file("second.png", in: sources), typeIdentifier: UTType.png.identifier, index: 0,
      into: unfinished)
    let batch = inbox.pending(now: now)
    #expect(batch == SharedItemBatch(items: [item], unsupported: [], discarded: 0))
    #expect(
      try Data(contentsOf: try inbox.fileURL(for: attachment, of: item)) == pixel)
    #expect(item.draftText == "分享 shared\nhttps://example.com/a?b=1")

    // An extension ended before committing leaves a staging directory that is cleared later.
    #expect(FileManager.default.fileExists(atPath: unfinished.directory.path))
    _ = inbox.pending(now: now.addingTimeInterval(ShareInbox.stagingLifetime / 2))
    #expect(FileManager.default.fileExists(atPath: unfinished.directory.path))
    _ = inbox.pending(now: now.addingTimeInterval(ShareInbox.stagingLifetime + 60))
    #expect(!FileManager.default.fileExists(atPath: unfinished.directory.path))

    let cancelled = try inbox.stage()
    inbox.discard(cancelled)
    #expect(!FileManager.default.fileExists(atPath: cancelled.directory.path))

    try inbox.remove(item.id)
    try inbox.remove(item.id)
    #expect(inbox.pending(now: now).items.isEmpty)
  }

  @Test func onlyWebLinksAndTheTextLimitAreKept() throws {
    let container = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: container) }
    let inbox = ShareInbox(container: container)
    for link in [
      "mailto:someone@example.com", "file:///tmp/a.png", "javascript:alert(1)", "https://",
    ] {
      let item = try inbox.commit(
        try inbox.stage(), text: "x", link: URL(string: link), attachments: [], now: now)
      #expect(item.link == nil)
    }
    let long = String(repeating: "字", count: ShareInbox.maximumTextLength + 10)
    let item = try inbox.commit(try inbox.stage(), text: long, link: nil, attachments: [], now: now)
    #expect(item.text.count == ShareInbox.maximumTextLength)
    #expect(inbox.pending(now: now).items.count == 5)

    let staging = try inbox.stage()
    let source = try file("a.png", in: container)
    #expect(throws: ShareInboxError.tooManyAttachments) {
      try inbox.copy(
        source, typeIdentifier: "public.png", index: ShareInbox.maximumAttachments, into: staging)
    }
    // A manifest may only name files the staging directory holds.
    #expect(throws: ShareInboxError.invalidReference) {
      try inbox.commit(
        staging, text: "", link: nil,
        attachments: [
          SharedAttachment(fileName: "../a.png", typeIdentifier: "public.png", byteCount: 1)
        ])
    }
    #expect(throws: ShareInboxError.invalidReference) {
      try inbox.commit(
        staging, text: "", link: nil,
        attachments: [
          SharedAttachment(fileName: "missing.png", typeIdentifier: "public.png", byteCount: 1)
        ])
    }
    #expect(throws: ShareInboxError.sourceUnavailable) {
      try inbox.copy(
        container.appendingPathComponent("gone.png"), typeIdentifier: "public.png", index: 0,
        into: staging)
    }
  }

  @Test func entriesFromANewerBuildStayAndDamagedOnesAreCountedAndRemoved() throws {
    let container = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: container) }
    let inbox = ShareInbox(container: container)
    let root = inbox.root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    func entry(_ manifest: String, id: UUID = UUID(), files: [String] = []) throws -> URL {
      let directory = root.appendingPathComponent(id.uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data(manifest.utf8).write(to: directory.appendingPathComponent("item.json"))
      for name in files { _ = try file(name, in: directory) }
      return directory
    }
    let future = UUID()
    let newer = try entry(#"{"version":2,"somethingNew":true}"#, id: future)
    let damaged = [
      try entry(#"{"version":0}"#),
      try entry("not json"),
      try entry(
        #"{"version":1,"createdAt":0,"text":"","attachments":[{"fileName":"missing.png","typeIdentifier":"public.png","byteCount":1}]}"#
      ),
      try entry(
        #"{"version":1,"createdAt":0,"text":"","attachments":[{"fileName":"../item.json","typeIdentifier":"public.png","byteCount":1}]}"#
      ),
      try entry(
        #"{"version":1,"createdAt":0,"text":"","link":"mailto:a@example.com","attachments":[]}"#),
    ]
    let good = try entry(
      #"{"version":1,"createdAt":0,"text":"ok","attachments":[{"fileName":"attachment-0.png","typeIdentifier":"public.png","byteCount":1}]}"#,
      files: ["attachment-0.png"])
    let stranger = root.appendingPathComponent("not-a-share")
    try FileManager.default.createDirectory(at: stranger, withIntermediateDirectories: true)

    let batch = inbox.pending(now: now)
    #expect(batch.items.map(\.text) == ["ok"])
    #expect(batch.items.first?.id.uuidString == good.lastPathComponent)
    #expect(batch.unsupported == [UnsupportedSharedItem(id: future, version: 2)])
    #expect(batch.discarded == damaged.count)
    #expect(FileManager.default.fileExists(atPath: newer.path))
    #expect(FileManager.default.fileExists(atPath: stranger.path))
    #expect(damaged.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
  }

  @Test func theDraftTextAddsTheLinkOnlyWhenTheTextLacksIt() {
    func item(_ text: String, _ link: String?) -> SharedItem {
      SharedItem(
        id: UUID(), createdAt: now, text: text, link: link.flatMap(URL.init(string:)),
        attachments: [])
    }
    #expect(item("", "https://example.com").draftText == "https://example.com")
    #expect(item("Look", "https://example.com").draftText == "Look\nhttps://example.com")
    #expect(
      item("Look https://example.com", "https://example.com").draftText
        == "Look https://example.com")
    #expect(item("Look", nil).draftText == "Look")
  }
}

struct ShareReaderTests {
  private func reading(
    _ items: [NSExtensionItem]
  ) async throws -> (ShareContent, ShareInbox, ShareStaging, URL) {
    let container = try temporaryDirectory()
    let inbox = ShareInbox(container: container)
    let staging = try inbox.stage()
    return (
      await ShareReader.read(items, inbox: inbox, staging: staging), inbox, staging, container
    )
  }

  @Test(.timeLimit(.minutes(1)))
  func test_PLATFORM_03_textOneWebLinkAndUpToFourImagesAreKept() async throws {
    let sources = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: sources) }
    let item = NSExtensionItem()
    item.attributedContentText = NSAttributedString(string: "  A title \n")
    var providers: [NSItemProvider] = [
      NSItemProvider(object: "A title" as NSString),
      NSItemProvider(object: "Second line" as NSString),
      NSItemProvider(object: URL(string: "https://example.com/page")! as NSURL),
      NSItemProvider(object: URL(string: "https://example.com/other")! as NSURL),
      NSItemProvider(object: URL(string: "mailto:someone@example.com")! as NSURL),
      NSItemProvider(item: Data([1, 2, 3]) as NSData, typeIdentifier: "com.example.unknown"),
    ]
    for index in 0..<5 {
      providers.append(
        try #require(NSItemProvider(contentsOf: try file("p\(index).png", in: sources))))
    }
    item.attachments = providers
    let (content, inbox, staging, container) = try await reading([item])
    defer { try? FileManager.default.removeItem(at: container) }
    #expect(content.text == "A title\nSecond line")
    #expect(content.link == URL(string: "https://example.com/page"))
    #expect(
      content.attachments.map(\.fileName) == (0..<4).map { "attachment-\($0).png" })
    #expect(content.attachments.allSatisfy { $0.typeIdentifier == UTType.png.identifier })
    // The second web link, the mail link, the unknown item and the fifth image.
    #expect(content.skipped == 4)
    #expect(!content.textTrimmed)

    let saved = try inbox.commit(
      staging, text: content.text, link: content.link, attachments: content.attachments)
    for attachment in saved.attachments {
      #expect(try Data(contentsOf: try inbox.fileURL(for: attachment, of: saved)) == pixel)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func longTextIsCutAndAnEmptyShareIsEmpty() async throws {
    let item = NSExtensionItem()
    item.attributedContentText = NSAttributedString(
      string: String(repeating: "a", count: ShareInbox.maximumTextLength + 1))
    let (content, _, _, container) = try await reading([item])
    defer { try? FileManager.default.removeItem(at: container) }
    #expect(content.textTrimmed)
    #expect(content.text.count == ShareInbox.maximumTextLength)

    let (empty, _, _, other) = try await reading([NSExtensionItem()])
    defer { try? FileManager.default.removeItem(at: other) }
    #expect(empty.isEmpty)
    #expect(empty.skipped == 0)
  }
}

@MainActor private final class Calls {
  var completed = 0
  var dismissed = 0
}

@MainActor struct ShareSheetModelTests {
  @Test(.timeLimit(.minutes(1)))
  func test_PLATFORM_03_savingCommitsOnceAndCancellingLeavesNothing() async throws {
    let container = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: container) }
    let inbox = ShareInbox(container: container)
    let calls = Calls()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let model = ShareSheetModel(
      inbox: inbox, now: { now }, complete: { calls.completed += 1 },
      dismiss: { calls.dismissed += 1 })
    #expect(model.phase == .reading)
    #expect(!model.canSave)
    let item = NSExtensionItem()
    item.attributedContentText = NSAttributedString(string: "Shared text")
    await model.load([item])
    #expect(model.phase == .ready)
    #expect(model.content.text == "Shared text")
    model.save()
    model.save()
    #expect(model.phase == .saved)
    #expect(calls.completed == 1)
    let saved = inbox.pending(now: now).items
    #expect(saved.map(\.text) == ["Shared text"])
    #expect(saved.map(\.createdAt) == [now])

    let cancelling = ShareSheetModel(
      inbox: inbox, complete: { calls.completed += 1 }, dismiss: { calls.dismissed += 1 })
    await cancelling.load([item])
    cancelling.cancel()
    #expect(calls.dismissed == 1)
    #expect(calls.completed == 1)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: inbox.root.path) == [
        saved[0].id.uuidString
      ])
  }

  @Test(.timeLimit(.minutes(1)))
  func nothingToKeepAndNoContainerAreShownAsSuch() async throws {
    let container = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: container) }
    let inbox = ShareInbox(container: container)
    let empty = ShareSheetModel(inbox: inbox, complete: {}, dismiss: {})
    let item = NSExtensionItem()
    item.attachments = [
      NSItemProvider(item: Data([1]) as NSData, typeIdentifier: "com.example.unknown")
    ]
    await empty.load([item])
    #expect(empty.phase == .nothing)
    #expect(empty.content.skipped == 1)
    #expect(try FileManager.default.contentsOfDirectory(atPath: inbox.root.path).isEmpty)

    let unavailable = ShareSheetModel(inbox: nil, complete: {}, dismiss: {})
    await unavailable.load([item])
    #expect(unavailable.phase == .unavailable)
    unavailable.save()
    #expect(unavailable.phase == .unavailable)
  }
}
