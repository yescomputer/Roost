public import Foundation
public import RoostIdentity

/// Minimal byte storage for `ActiveAccountPointer`, allowing production to use `UserDefaults`
/// while unit tests use in-memory storage and isolated test runs store files inside their run root.
@MainActor
public protocol ActiveAccountPointerStorage: AnyObject {
  func readData() -> Data?
  func writeData(_ data: Data?) throws
}

@MainActor
public final class UserDefaultsAccountPointerStorage: ActiveAccountPointerStorage {
  private let defaults: UserDefaults
  private let key: String

  public init(defaults: UserDefaults = .standard, key: String = "roost.active-account") {
    self.defaults = defaults
    self.key = key
  }

  public func readData() -> Data? {
    defaults.data(forKey: key)
  }

  public func writeData(_ data: Data?) throws {
    if let data {
      defaults.set(data, forKey: key)
    } else {
      defaults.removeObject(forKey: key)
    }
  }
}

@MainActor
public final class InMemoryAccountPointerStorage: ActiveAccountPointerStorage {
  public var data: Data?

  public init(data: Data? = nil) {
    self.data = data
  }

  public func readData() -> Data? { data }

  public func writeData(_ data: Data?) {
    self.data = data
  }
}

@MainActor
public final class FileAccountPointerStorage: ActiveAccountPointerStorage {
  public let fileURL: URL

  public init(fileURL: URL) {
    self.fileURL = fileURL
  }

  public func readData() -> Data? {
    try? Data(contentsOf: fileURL)
  }

  public func writeData(_ data: Data?) throws {
    if let data {
      let directory = fileURL.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: fileURL, options: .atomic)
    } else if FileManager.default.fileExists(atPath: fileURL.path) {
      try FileManager.default.removeItem(at: fileURL)
    }
  }
}

/// Persists the currently selected account ID independently of the account collection and
/// Keychain credentials so selection state never mutates account records or secrets.
@MainActor
public final class ActiveAccountPointer {
  private let storage: any ActiveAccountPointerStorage

  public init(storage: any ActiveAccountPointerStorage) {
    self.storage = storage
  }

  public convenience init(defaults: UserDefaults = .standard, key: String = "roost.active-account")
  {
    self.init(storage: UserDefaultsAccountPointerStorage(defaults: defaults, key: key))
  }

  public static func inMemory(
    storage: InMemoryAccountPointerStorage = InMemoryAccountPointerStorage()
  ) -> ActiveAccountPointer {
    ActiveAccountPointer(storage: storage)
  }

  public static func file(at fileURL: URL) -> ActiveAccountPointer {
    ActiveAccountPointer(storage: FileAccountPointerStorage(fileURL: fileURL))
  }

  public func read() -> AccountID? {
    guard let data = storage.readData(),
      let account = try? JSONDecoder().decode(AccountID.self, from: data),
      !account.userID.isEmpty
    else { return nil }
    return account
  }

  public func write(_ account: AccountID?) throws {
    if let account {
      try storage.writeData(try JSONEncoder().encode(account))
    } else {
      try storage.writeData(nil)
    }
  }
}
