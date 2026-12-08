import Foundation
import RoostShare
import Testing

struct ShareDestinationTests {
  @Test func conversationIDSanitizerRejectsPathsAndControlCharacters() {
    #expect(ShareDestination.sanitizedConversationID("conv-123") == "conv-123")
    #expect(ShareDestination.sanitizedConversationID("  conv_456  ") == "conv_456")
    #expect(ShareDestination.sanitizedConversationID("") == nil)
    #expect(ShareDestination.sanitizedConversationID("..") == nil)
    #expect(ShareDestination.sanitizedConversationID("a/b") == nil)
    #expect(ShareDestination.sanitizedConversationID("bad\nline") == nil)
  }

  @Test func openURLBuildsTypedRoostShareRoutes() {
    #expect(ShareInbox.openURL(for: .draft).absoluteString == "roost://share/compose")
    #expect(
      ShareInbox.openURL(for: .message(conversationID: nil)).absoluteString
        == "roost://share/chat")
    #expect(
      ShareInbox.openURL(for: .message(conversationID: "conv-99")).absoluteString
        == "roost://share/chat/conv-99")
    #expect(
      ShareInbox.openURL(for: .message(conversationID: "../escape")).absoluteString
        == "roost://share/chat")
  }

  @Test func inboxRoundTripsMessageDestinationAndDefaultsLegacyManifestsToDraft() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("roost-share-dest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = ShareInbox(container: root)

    let staging = try inbox.stage()
    let saved = try inbox.commit(
      staging, text: "Check this out", link: URL(string: "https://example.com"), attachments: [],
      destination: .message(conversationID: "conv-7"))
    #expect(saved.destination == .message(conversationID: "conv-7"))

    // Legacy v1 manifest without destination field remains readable as .draft.
    let legacyID = UUID()
    let legacyDir = inbox.root.appendingPathComponent(legacyID.uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
    let legacyJSON = Data(
      #"{"version":1,"createdAt":0,"text":"Legacy draft","attachments":[]}"#.utf8)
    try legacyJSON.write(to: legacyDir.appendingPathComponent("item.json"))

    let batch = inbox.pending()
    #expect(batch.items.count == 2)
    let reloadedMessage = try #require(batch.items.first { $0.id == saved.id })
    #expect(reloadedMessage.destination == .message(conversationID: "conv-7"))
    let reloadedLegacy = try #require(batch.items.first { $0.id == legacyID })
    #expect(reloadedLegacy.destination == .draft)
  }

  @Test @MainActor func shareSheetSaveAndOpenInvokesHostURLCallbackWithoutAutoSending() async throws
  {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("roost-share-open-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = ShareInbox(container: root)
    var openedURLs: [URL] = []
    var completed = 0

    let model = ShareSheetModel(
      inbox: inbox,
      initialDestination: .message(conversationID: "conv-42"),
      complete: { completed += 1 },
      dismiss: {},
      openURL: { openedURLs.append($0) })

    let item = NSExtensionItem()
    item.attributedContentText = NSAttributedString(string: "Hello from Share Sheet")
    await model.load([item])
    #expect(model.phase == .ready)
    #expect(model.canSave)

    model.save(openHostApp: true)
    #expect(model.phase == .saved)
    #expect(completed == 1)
    #expect(openedURLs.map(\.absoluteString) == ["roost://share/chat/conv-42"])
  }
}
