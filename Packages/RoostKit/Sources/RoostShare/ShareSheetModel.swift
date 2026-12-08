public import Foundation
public import Observation

/// The share sheet's state. The extension hosts it; saving leaves one committed inbox entry and
/// cancelling leaves nothing.
@MainActor @Observable public final class ShareSheetModel {
  public enum Phase: Sendable, Equatable {
    case reading
    case ready
    case saving
    case saved
    /// The entry could not be written.
    case failed
    /// The app group container is unavailable.
    case unavailable
    /// Nothing in the share is something Roost keeps.
    case nothing
  }

  public private(set) var phase: Phase = .reading
  public private(set) var content = ShareContent()
  public var destination: ShareDestination

  private let inbox: ShareInbox?
  private let now: @MainActor () -> Date
  private let complete: @MainActor () -> Void
  private let dismiss: @MainActor () -> Void
  private let openURL: (@MainActor (URL) -> Void)?
  private var staging: ShareStaging?

  /// `complete` ends the request after saving; `dismiss` cancels it.
  public init(
    inbox: ShareInbox?,
    initialDestination: ShareDestination = .draft,
    now: @escaping @MainActor () -> Date = { Date() },
    complete: @escaping @MainActor () -> Void,
    dismiss: @escaping @MainActor () -> Void,
    openURL: (@MainActor (URL) -> Void)? = nil
  ) {
    self.inbox = inbox
    self.destination = initialDestination
    self.now = now
    self.complete = complete
    self.dismiss = dismiss
    self.openURL = openURL
  }

  public var canSave: Bool {
    guard phase == .ready else { return false }
    if case .message = destination {
      return !content.text.isEmpty || content.link != nil
    }
    return true
  }

  public func load(_ items: [NSExtensionItem]) async {
    await load { inbox, staging in await ShareReader.read(items, inbox: inbox, staging: staging) }
  }

  func load(_ read: (ShareInbox, ShareStaging) async -> ShareContent) async {
    guard phase == .reading, staging == nil else { return }
    guard let inbox else {
      phase = .unavailable
      return
    }
    guard let staging = try? inbox.stage() else {
      phase = .failed
      return
    }
    self.staging = staging
    content = await read(inbox, staging)
    guard self.staging == staging else { return }
    if content.isEmpty {
      inbox.discard(staging)
      self.staging = nil
      phase = .nothing
    } else {
      phase = .ready
    }
  }

  public func save(openHostApp: Bool = false) {
    guard canSave, let inbox, let staging else { return }
    phase = .saving
    do {
      try inbox.commit(
        staging, text: content.text, link: content.link, attachments: content.attachments,
        destination: destination, now: now())
      self.staging = nil
      phase = .saved
      if openHostApp {
        openURL?(ShareInbox.openURL(for: destination))
      }
      complete()
    } catch {
      phase = .failed
    }
  }

  public func cancel() {
    if let staging { inbox?.discard(staging) }
    staging = nil
    dismiss()
  }
}
