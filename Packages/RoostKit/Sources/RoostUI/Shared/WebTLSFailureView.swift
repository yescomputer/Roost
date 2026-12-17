#if canImport(UIKit)
  package import SwiftUI

  /// A terminal trust failure replaces the web page with a page state, as the sheet's other
  /// failures do; the sheet's close button remains available.
  package struct WebTLSFailureView: View {
    let host: String
    package init(host: String) { self.host = host }

    package var body: some View {
      PageState(
        failure: Text("Unable to verify the secure connection"), systemImage: "lock.shield",
        description: Text("Roost cannot continue to \(host).")
      )
      .accessibilityIdentifier("web-tls-failure")
    }
  }
#endif
