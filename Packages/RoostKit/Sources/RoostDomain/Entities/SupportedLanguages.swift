public struct SupportedLanguage: Sendable, Equatable, Identifiable {
  public var id: String { code }
  public let code: String
  public let name: String?
  public let localName: String?
  public let status: String?
  public var selectable: Bool {
    name?.isEmpty == false && localName?.isEmpty == false
      && ["production", "beta"].contains(status ?? "")
  }
  public init(code: String, name: String?, localName: String?, status: String?) {
    self.code = code
    self.name = name
    self.localName = localName
    self.status = status
  }
}
