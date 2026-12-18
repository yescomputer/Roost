import Foundation
import RoostShare
import SwiftUI
import UIKit

/// The share sheet. What the user saves is left whole in the app group inbox; Roost turns it
/// into a draft for the account in use the next time it opens.
/// The extension holds no account, credential or database, and never posts or sends.
final class ShareViewController: UIViewController {
  private var model: ShareSheetModel?
  private var openHostHandler: ((URL) -> Void)?

  override func viewDidLoad() {
    super.viewDidLoad()
    let model = ShareSheetModel(
      inbox: ShareInbox.shared(),
      initialDestination: .draft,
      complete: { [weak self] in
        self?.extensionContext?.completeRequest(returningItems: nil)
      },
      dismiss: { [weak self] in
        self?.extensionContext?.cancelRequest(
          withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
      },
      openURL: { [weak self] url in
        self?.openHostHandler?(url)
      })
    self.model = model
    let host = UIHostingController(
      rootView: ShareView(
        model: model,
        registerOpenURL: { [weak self] handler in self?.openHostHandler = handler }))
    addChild(host)
    host.view.frame = view.bounds
    host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(host.view)
    host.didMove(toParent: self)
    let items = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
    Task { await model.load(items) }
  }
}

struct ShareView: View {
  let model: ShareSheetModel
  let registerOpenURL: (@escaping @MainActor (URL) -> Void) -> Void
  @Environment(\.openURL) private var openURL

  var body: some View {
    NavigationStack {
      Form { content }
        .navigationTitle("Save to Roost")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            // The app's sheet close control (`ModalCloseButton`): the system close mark.
            Button(role: .close) { model.cancel() }
              .keyboardShortcut(.cancelAction)
              .accessibilityIdentifier("share-cancel")
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Save") { model.save() }
              .disabled(!model.canSave)
              .accessibilityIdentifier("share-save")
          }
        }
        .onAppear {
          registerOpenURL { url in openURL(url) }
        }
    }
  }

  @ViewBuilder private var content: some View {
    switch model.phase {
    case .reading:
      ProgressView("Reading what you shared…")
        .frame(maxWidth: .infinity)
    case .unavailable:
      ContentUnavailableView(
        "Roost can't save shares",
        systemImage: "tray.and.arrow.down",
        description: Text("Roost's shared storage is not available on this device."))
    case .nothing:
      ContentUnavailableView(
        "Nothing to save",
        systemImage: "doc.questionmark",
        description: Text("Roost keeps text, one web link, and up to four images or videos."))
    case .failed:
      ContentUnavailableView(
        "Couldn't save",
        systemImage: "exclamationmark.triangle",
        description: Text("Roost could not keep what you shared. Try again."))
    case .ready, .saving, .saved:
      preview
    }
  }

  @ViewBuilder private var preview: some View {
    let content = model.content
    if !content.text.isEmpty {
      Section("Text") {
        Text(content.text).lineLimit(10)
      }
    }
    if let link = content.link {
      Section("Link") {
        Text(link.absoluteString).lineLimit(3)
      }
    }
    if !content.attachments.isEmpty {
      Section {
        Text("Images and videos: \(content.attachments.count)")
      }
    }
    Section {
      if content.textTrimmed {
        Text("The text was too long and was shortened.")
      }
      if content.skipped > 0 {
        Text("Items Roost doesn't keep were left out: \(content.skipped).")
      }
      Text(
        "The next time you open Roost, this is added to the drafts of the account you're using. Nothing is posted."
      )
      .foregroundStyle(.secondary)
      Button("Save and open Roost") {
        model.save(openHostApp: true)
      }
      .disabled(!model.canSave)
      .accessibilityIdentifier("share-save-and-open")
    }
  }
}
