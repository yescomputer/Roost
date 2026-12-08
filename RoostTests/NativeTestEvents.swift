import Observation
import UIKit
import WebKit

/// Rendering is checked on actual display callbacks; waiting never invents a render delay.
@MainActor private final class NativeFrames: NSObject {
  let events = TestEvents<Void>(bufferingPolicy: .bufferingNewest(1))
  private var link: CADisplayLink?
  func start() {
    let link = CADisplayLink(target: self, selector: #selector(frame))
    self.link = link
    link.add(to: .main, forMode: .common)
  }
  @objc private func frame() { events.send(()) }
  func stop() {
    link?.invalidate()
    link = nil
    events.finish()
  }
}

@MainActor func waitForNativeFrame(
  timeout: Duration = .seconds(5),
  _ condition: @escaping @MainActor @Sendable () async throws -> Bool
) async throws {
  try await withTestDeadline(timeout) { try await observeNativeFrames(condition) }
}

@MainActor private func observeNativeFrames(
  _ condition: @escaping @MainActor @Sendable () async throws -> Bool
) async throws {
  let frames = NativeFrames()
  frames.start()
  defer { frames.stop() }
  var iterator = frames.events.stream.makeAsyncIterator()
  while !(try await condition()) {
    guard await iterator.next() != nil else { throw CancellationError() }
  }
}

@MainActor func nextNativeFrame() async throws {
  try await withTestDeadline(.seconds(5)) { try await observeOneNativeFrame() }
}

@MainActor private func observeOneNativeFrame() async throws {
  let frames = NativeFrames()
  frames.start()
  defer { frames.stop() }
  _ = try await frames.events.next()
}

/// Synthetic pages explicitly signal DOM readiness and completion of their scripted work.
@MainActor @Observable final class TestWebSignals: NSObject, WKScriptMessageHandler {
  private(set) var ready = false
  private(set) var finished = false
  init(_ configuration: WKWebViewConfiguration) {
    super.init()
    configuration.userContentController.add(self, name: "roostTestSignals")
    configuration.userContentController.addUserScript(
      WKUserScript(
        source: """
          (() => {
            const notify = kind => webkit.messageHandlers.roostTestSignals.postMessage(kind);
            let finished = false;
            Object.defineProperty(window, '__finished', {
              configurable: true, get: () => finished,
              set: value => { finished = value; if (value === true) notify('finished'); }
            });
            document.addEventListener('DOMContentLoaded', () => notify('ready'), {once:true});
          })();
          """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
  }
  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    if message.body as? String == "ready" { ready = true }
    if message.body as? String == "finished" { finished = true }
  }
}
