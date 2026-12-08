import Foundation
import RoostLinks
import UIKit
import UniformTypeIdentifiers
import os

/// A service extension has no view controller or view-service connection. No account or
/// storage is accessed, and each provider callback completes only its own request.
final class ActionRequestHandler: NSObject, NSExtensionRequestHandling {
  func beginRequest(with context: NSExtensionContext) {
    let items = context.inputItems.compactMap { $0 as? NSExtensionItem }
    guard items.count <= 16,
      let provider = items.flatMap({ $0.attachments ?? [] }).first(where: {
        $0.hasItemConformingToTypeIdentifier(UTType.propertyList.identifier)
      })
    else {
      context.cancelRequest(withError: Self.unsupported())
      return
    }
    let request = Request(context)
    provider.loadItem(forTypeIdentifier: UTType.propertyList.identifier, options: nil) {
      item, error in
      let dictionary = item as? [String: Any]
      let input = dictionary?[NSExtensionJavaScriptPreprocessingResultsKey] as? [String: Any]
      let link = (input?["url"] as? String).flatMap(URL.init(string:)).flatMap(
        LinkGrammar.liveOpeningURL(for:))
      request.complete(error == nil ? link : nil)
    }
  }
  private static func unsupported() -> NSError {
    NSError(
      domain: "RoostOpening", code: 1,
      userInfo: [
        NSLocalizedDescriptionKey: String(
          localized: "Roost cannot open this page. Choose a supported X link in Safari.")
      ])
  }
  /// Foundation delivers the provider callback on an arbitrary queue. Keep the non-Sendable
  /// context inside the lock after beginRequest, and consume it once without exposing it.
  private final class Request: Sendable {
    private let context: OSAllocatedUnfairLock<NSExtensionContext?>
    init(_ context: NSExtensionContext) {
      self.context = OSAllocatedUnfairLock(uncheckedState: context)
    }
    func complete(_ link: URL?) {
      context.withLock { value in
        guard let context = value else { return }
        value = nil
        let response: [String: String]
        if let link {
          response = ["deeplink": link.absoluteString]
        } else {
          response = ["errorMessage": ActionRequestHandler.unsupported().localizedDescription]
        }
        let result = [NSExtensionJavaScriptFinalizeArgumentKey: response]
        let output = NSExtensionItem()
        output.attachments = [
          NSItemProvider(
            item: result as NSDictionary, typeIdentifier: UTType.propertyList.identifier)
        ]
        context.completeRequest(returningItems: [output])
      }
    }
  }
}
