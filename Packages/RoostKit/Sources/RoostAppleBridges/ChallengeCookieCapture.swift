import Foundation
import RoostCredentials
import RoostPlatform

/// Starts only after an accepted main document finishes. Cookie notifications wake a local
/// read; once clearance cookies are seen, a second read after a brief coalescing pause confirms
/// the value before the bridge completes. Resetting for navigation, retry or dismissal
/// invalidates both reads and pending delivery.
@MainActor
final class ChallengeCookieCapture {
  private let page: URL
  private let readCookies: @MainActor () async -> [CookieRecord]
  private let settle: @MainActor () async throws -> Void
  private let complete: @MainActor ([CookieRecord]) -> Void
  private var enabled = false
  private var allowsEmpty = false
  private var pending: [CookieRecord]?
  private var readID = UUID()
  private var settleID = UUID()
  private var reading: Task<Void, Never>?
  private var settling: Task<Void, Never>?
  private var finalizingRead = false
  private var pendingCookieChange = false

  init(
    page: URL, readCookies: @escaping @MainActor () async -> [CookieRecord],
    settle: @escaping @MainActor () async throws -> Void = {
      try await Task.sleep(for: .milliseconds(200))
    },
    complete: @escaping @MainActor ([CookieRecord]) -> Void
  ) {
    self.page = page
    self.readCookies = readCookies
    self.settle = settle
    self.complete = complete
  }

  func begin(allowsEmpty: Bool) {
    reset()
    enabled = true
    self.allowsEmpty = allowsEmpty
    cookiesDidChange()
  }

  func reset() {
    enabled = false
    readID = UUID()
    settleID = UUID()
    reading?.cancel()
    settling?.cancel()
    reading = nil
    settling = nil
    pending = nil
    finalizingRead = false
    pendingCookieChange = false
  }

  func cookiesDidChange() {
    if finalizingRead {
      pendingCookieChange = true
      return
    }
    inspect(finalizing: nil)
  }

  private func inspect(finalizing: [CookieRecord]?) {
    guard enabled else { return }
    reading?.cancel()
    finalizingRead = finalizing != nil
    let id = UUID()
    readID = id
    let readCookies = readCookies
    reading = Task { [weak self] in
      let all = await readCookies()
      guard let self, self.enabled, self.readID == id, !Task.isCancelled else { return }
      self.reading = nil
      let wasFinalizing = self.finalizingRead
      self.finalizingRead = false
      let hadPendingChange = self.pendingCookieChange
      self.pendingCookieChange = false
      let now = Date()
      let cookies = ChallengeClearance.cloudflare.cookies(all, for: self.page)
        .filter { !$0.value.isEmpty && ($0.expires.map { $0 > now } ?? true) }
        .sorted { ($0.domain, $0.path, $0.name) < ($1.domain, $1.path, $1.name) }
      guard self.allowsEmpty || !cookies.isEmpty else {
        self.settling?.cancel()
        self.settling = nil
        self.settleID = UUID()
        self.pending = nil
        if wasFinalizing, hadPendingChange { self.inspect(finalizing: nil) }
        return
      }
      if finalizing == cookies {
        self.reset()
        self.complete(cookies)
        return
      }
      self.observe(cookies)
      if wasFinalizing, hadPendingChange { self.inspect(finalizing: nil) }
    }
  }

  private func observe(_ cookies: [CookieRecord]) {
    if pending != cookies {
      settling?.cancel()
      settling = nil
      pending = cookies
    }
    // Unrelated cookie notifications do not postpone an otherwise stable clearance.
    guard settling == nil else { return }
    let id = UUID()
    settleID = id
    let settle = settle
    settling = Task { [weak self] in
      do { try await settle() } catch { return }
      guard let self, self.enabled, self.settleID == id, !Task.isCancelled else { return }
      self.settling = nil
      self.inspect(finalizing: cookies)
    }
  }
}
