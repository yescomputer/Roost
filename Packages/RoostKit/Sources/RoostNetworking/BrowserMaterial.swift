public import Foundation
public import RoostIdentity

public enum BrowserMaterialError: Error, Sendable, Equatable { case superseded, invalidHeader }

/// Produces `x-client-transaction-id` from browser material (X-WEB-03 / X-WEB-04). The contract
/// snapshot does not contain the algorithm (plan decision D3), so no generator ships by default
/// and requests omit the header until a verified implementation is supplied.
public protocol TransactionIDGenerating: Sendable {
  associatedtype Material: Sendable
  /// Fetches and parses fresh material with the account's own browser profile.
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> Material
  func transactionID(method: String, path: String, material: Material) throws -> String
}

public protocol TransactionStamping: Sendable {
  func header(method: String, url: URL, owner: AccountRef, profile: BrowserProfile) async throws
    -> String
  /// Fetches the account's material ahead of a request; already cached material is kept.
  func refresh(owner: AccountRef, profile: BrowserProfile) async throws
  func discard(_ account: AccountID) async
}

/// An independent cache domain per account and browser profile. Material is shared by requests
/// of one account and fetched once at a time.
public actor BrowserMaterialCache<Generator: TransactionIDGenerating>: TransactionStamping {
  private struct ProfileKey: Hashable {
    let version: Int
    let userAgent: String
    let acceptLanguage: String
    init(_ profile: BrowserProfile) {
      version = profile.version
      userAgent = profile.userAgent
      acceptLanguage = profile.acceptLanguage
    }
  }
  private struct Entry {
    let key: ProfileKey
    let material: Generator.Material
  }
  private struct Flight {
    let id: UUID
    let key: ProfileKey
    let task: Task<Generator.Material, any Error>
  }
  private let generator: Generator
  private var entries: [AccountID: Entry] = [:]
  private var flights: [AccountID: Flight] = [:]

  public init(generator: Generator) { self.generator = generator }

  public func header(method: String, url: URL, owner: AccountRef, profile: BrowserProfile)
    async throws -> String
  {
    let entry = try await entry(owner: owner, profile: profile)
    try Task.checkCancellation()
    let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
    let value = try generator.transactionID(
      method: method.uppercased(), path: path.isEmpty ? "/" : path, material: entry.material)
    guard !value.isEmpty,
      value.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value < 127 })
    else { throw BrowserMaterialError.invalidHeader }
    return value
  }

  public func refresh(owner: AccountRef, profile: BrowserProfile) async throws {
    _ = try await entry(owner: owner, profile: profile)
  }

  public func discard(_ account: AccountID) {
    entries.removeValue(forKey: account)
    flights.removeValue(forKey: account)?.task.cancel()
  }

  private func entry(owner: AccountRef, profile: BrowserProfile) async throws -> Entry {
    let key = ProfileKey(profile)
    if let entry = entries[owner.id], entry.key == key { return entry }
    let flight: Flight
    if let existing = flights[owner.id], existing.key == key {
      flight = existing
    } else {
      flights[owner.id]?.task.cancel()
      let generator = generator
      flight = Flight(
        id: UUID(), key: key,
        task: Task { try await generator.material(for: owner, profile: profile) })
      flights[owner.id] = flight
    }
    let material: Generator.Material
    do { material = try await flight.task.value } catch {
      if flights[owner.id]?.id == flight.id { flights.removeValue(forKey: owner.id) }
      throw error
    }
    guard flights[owner.id]?.id == flight.id else {
      // Discarded or replaced while fetching; another waiter may already have installed newer
      // material for the same profile.
      if let entry = entries[owner.id], entry.key == key { return entry }
      throw BrowserMaterialError.superseded
    }
    flights.removeValue(forKey: owner.id)
    let entry = Entry(key: key, material: material)
    entries[owner.id] = entry
    return entry
  }
}
