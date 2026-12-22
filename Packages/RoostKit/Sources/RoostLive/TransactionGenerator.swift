public import Foundation
import RoostDomain
public import RoostIdentity
public import RoostNetworking
import RoostPlatform

/// Fetches and parses one page load's transaction material — the verification key and loading
/// frames from the home document, and the key-byte indices from the on-demand script — then
/// derives `x-client-transaction-id` from it (plan decision D3).
///
/// The independent Swift algorithm reproduces browser-generated headers (2026-09-26 golden
/// probe). Production assembly and endpoint enablement are separate gates; callers must still
/// use reviewed request descriptions and the account's own material cache.
public struct LiveTransactionGenerator: TransactionIDGenerating {
  public typealias Material = XClientTransactionMaterial

  private let pages: any WebClientPageLoading
  private let facts: WebScriptFacts?
  private let now: @Sendable () -> Int
  private let random: @Sendable () -> UInt8

  /// `now` is epoch milliseconds and `random` the per-request obfuscation byte; both are injected
  /// so a header is reproducible in the tests and against a golden vector.
  public init(
    pages: any WebClientPageLoading,
    facts: WebScriptFacts? = nil,
    now: @escaping @Sendable () -> Int = { Int(Date().timeIntervalSince1970 * 1000) },
    random: @escaping @Sendable () -> UInt8 = { UInt8.random(in: UInt8.min...UInt8.max) }
  ) {
    self.pages = pages
    self.facts = facts
    self.now = now
    self.random = random
  }

  /// The home document carries the verification key and the four loading frames; the on-demand
  /// script (or `x-web` `entry-client` preload module) carries the key-byte indices.
  public func material(for owner: AccountRef, profile: BrowserProfile) async throws
    -> XClientTransactionMaterial
  {
    let page = try await pages.homePage(owner: owner, profile: profile)
    if !pages.verifiesSessionUser, let userID = WebClientDocument.sessionUserID(in: page),
      userID != owner.id.userID
    {
      throw WebClientMaterialError.accountMismatch
    }
    let scriptURL = try WebClientDocument.transactionScript(in: page)
    if let known = await facts?.indices(for: scriptURL) {
      // Indices that do not fit this page's key are read again from the script.
      if let material = try? XClientTransaction.material(homeHTML: page, indices: known) {
        return material
      }
      await facts?.forget(scriptURL)
    }
    let primaryScript = try await pages.script(scriptURL, profile: profile)
    let indicesScript: String
    if let moduleURL = try WebClientDocument.transactionModuleURL(
      in: primaryScript, base: scriptURL)
    {
      indicesScript = try await pages.script(moduleURL, profile: profile)
    } else if let dynamic = try WebClientDocument.startupScript(
      .dynamic, in: primaryScript, base: scriptURL)
    {
      let source = try await pages.script(dynamic, profile: profile)
      let module = try WebClientDocument.middlewareScript(in: source, base: dynamic)
      indicesScript = try await pages.script(module, profile: profile)
    } else {
      indicesScript = primaryScript
    }
    let indices = try XClientTransaction.parseIndices(ondemandScript: indicesScript)
    let material = try XClientTransaction.material(homeHTML: page, indices: indices)
    await facts?.remember(indices: indices, for: scriptURL)
    return material
  }

  public func transactionID(method: String, path: String, material: XClientTransactionMaterial)
    throws -> String
  {
    XClientTransaction.transactionID(
      method: method, path: path, key: material.key, animationKey: material.animationKey,
      timeMilliseconds: now(), random: random())
  }
}
