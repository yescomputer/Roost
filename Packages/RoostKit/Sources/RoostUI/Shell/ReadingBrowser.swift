#if canImport(UIKit)
  import Observation
  import RoostIdentity
  import SafariServices
  import SwiftUI

  @MainActor @Observable
  final class ReadingBrowser {
    struct Request: Equatable {
      let url: URL
      let owner: AccountRef
    }
    private(set) var request: Request?
    func open(_ url: URL, owner: AccountRef, inApp: Bool) {
      guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
        return
      }
      if inApp {
        guard request == nil else { return }
        request = Request(url: url, owner: owner)
      } else {
        UIApplication.shared.open(url)
      }
    }
    func clear() { request = nil }
  }

  struct BrowserOpener {
    let open: @MainActor (URL) -> Void
  }

  /// Safari is presented modally from this scene's window, including when a gallery is open.
  /// The empty host never embeds Safari or reads its cookies or page contents.
  struct ReadingBrowserPresenter: UIViewControllerRepresentable {
    let browser: ReadingBrowser
    func makeUIViewController(context: Context) -> Host {
      Host(browser: browser)
    }
    func updateUIViewController(_ host: Host, context: Context) { host.synchronize() }
    static func dismantleUIViewController(_ host: Host, coordinator: Void) {
      host.close(animated: false)
    }

    final class Host: UIViewController, SFSafariViewControllerDelegate {
      let browser: ReadingBrowser
      private var safari: SFSafariViewController?
      init(browser: ReadingBrowser) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
      }
      required init?(coder: NSCoder) { nil }
      override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        synchronize()
      }
      func synchronize() {
        guard let request = browser.request else {
          close(animated: true)
          return
        }
        guard safari == nil, var presenter = view.window?.rootViewController else { return }
        while let presented = presenter.presentedViewController { presenter = presented }
        guard !presenter.isBeingDismissed, !presenter.isBeingPresented else { return }
        let controller = SFSafariViewController(url: request.url)
        controller.delegate = self
        safari = controller
        presenter.present(controller, animated: true)
      }
      /// Done already slides Safari away; it is only forgotten here, so nothing cuts that
      /// slide short.
      func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        if safari === controller { safari = nil }
        browser.clear()
      }
      /// Closes Safari for the app (another account, a cleared request) with the system's
      /// slide; only taking the host down closes it at once.
      func close(animated: Bool) {
        guard let safari else { return }
        self.safari = nil
        if safari.presentingViewController != nil, !safari.isBeingDismissed {
          safari.dismiss(animated: animated)
        }
      }
    }
  }
#endif
