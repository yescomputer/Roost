#if canImport(UIKit)
  package import SwiftUI

  /// A terminal trust failure replaces the web page; the sheet's Cancel remains available.
  package struct WebTLSFailureView: View {
    let host: String
    package init(host: String) { self.host = host }

    package var body: some View {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          Label(host, systemImage: "lock.shield").font(.headline)
          Text("The secure connection could not be verified. Roost cannot continue to this page.")
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("web-tls-failure")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
      }
    }
  }
#endif
