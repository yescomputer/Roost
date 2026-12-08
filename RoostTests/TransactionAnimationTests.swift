#if DEBUG
  @testable import RoostSynthetic
  import Foundation
  import RoostNetworking
  import Testing
  import WebKit

  @Suite(.serialized) struct TransactionAnimationTests {
    /// Compare the Swift math with WebKit's actual CSS animation and Number.toString(16),
    /// rather than a second implementation of the same arithmetic. All inputs are synthetic.
    @Test @MainActor
    func animationMatchesWebKitAcrossSyntheticPageKeys() async throws {
      let configuration = WKWebViewConfiguration()
      let signals = TestWebSignals(configuration)
      configuration.websiteDataStore = .nonPersistent()
      let webView = WKWebView(frame: .zero, configuration: configuration)
      webView.loadHTMLString("<html><body><div id='sample'></div></body></html>", baseURL: nil)
      try await waitForObservation({ signals.ready }, timeout: .seconds(10))
      let frames = (0..<4).map { frame in
        (0..<16).map { row in
          (0..<11).map { column in (frame * 100 + row * 10 + column * 3) % 256 }
        }
      }
      let indices = [13, 47, 26, 28]
      for seed in 0..<64 {
        var random = UInt64(seed + 1)
        let key = (0..<48).map { _ in
          random = random &* 6_364_136_223_846_793_005 &+ 1
          return UInt8(truncatingIfNeeded: random >> 24)
        }
        let row = frames[Int(key[5]) % 4][Int(key[indices[0]]) % 16]
        let frameTime = indices.dropFirst().reduce(1) { $0 * (Int(key[$1]) % 16) }
        let swift = try XClientTransaction.animationKey(
          key: key, frames: XClientTransactionFrames(frames: frames),
          indices: XClientTransactionIndices(all: indices))
        let javascript = """
          (() => {
            const row = \(row), element = document.getElementById('sample');
            const hex = n => n.toString(16).padStart(2, '0');
            const colors = [row.slice(0,3), row.slice(3,6)].map(c => '#' + c.map(hex).join(''));
            const rotation = Math.floor(row[6] * 300 / 255 + 60);
            const curves = row.slice(7).map((value,index) =>
              (value * (index % 2 ? 2 : 1) / 255 + (index % 2 ? -1 : 0)).toFixed(2));
            const animation = element.animate({ color: colors,
              transform: ['rotate(0deg)', 'rotate(' + rotation + 'deg)'],
              easing: 'cubic-bezier(' + curves.join(',') + ')' }, 4096);
            animation.pause(); animation.currentTime = Math.round(\(frameTime) / 10) * 10;
            const style = getComputedStyle(element);
            const result = [...(style.color + style.transform).matchAll(/([\\d.-]+)/g)]
              .map(m => Number(Number(m[0]).toFixed(2)).toString(16)).join('').replace(/[.-]/g,'');
            animation.cancel(); return result;
          })()
          """
        let browser = try await webView.evaluateJavaScript(javascript) as? String
        #expect(swift == browser, "Synthetic page key \(seed)")
      }
    }
  }
#endif
