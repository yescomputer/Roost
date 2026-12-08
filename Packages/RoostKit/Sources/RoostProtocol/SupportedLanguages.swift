import Foundation
public import RoostDomain
public import RoostIdentity

extension SupportedLanguage {
  public static func decode(_ data: JSONValue) throws -> [Self] {
    guard data.at(["errors"]) == nil,
      let items = data.at(["supported_languages", "supported_languages"])?.arrayValue,
      items.count <= 512
    else { throw NormalizationError.malformedInstructions }
    var result: [Self] = []
    var indices: [String: Int] = [:]
    var conflicts: Set<String> = []
    for item in items {
      // BCP-47 subtags are case-insensitive (`zh-Hans`, `pt-BR`); X's code is kept as sent.
      guard let code = item.at(["code"])?.stringValue,
        code.range(
          of: #"^[a-z]{2,3}(?:-[a-z0-9]{1,8}){0,2}$"#,
          options: [.regularExpression, .caseInsensitive]) != nil
      else { throw NormalizationError.malformedInstructions }
      func text(_ key: String) -> String? {
        guard let value = item.at([key])?.stringValue, !value.isEmpty, value.utf8.count <= 1024
        else { return nil }
        return value
      }
      let value = Self(
        code: code, name: text("name"), localName: text("local_name"), status: text("status"))
      if let index = indices[code] {
        let old = result[index]
        if let left = old.status, let right = value.status, left != right { conflicts.insert(code) }
        result[index] = Self(
          code: code, name: old.name ?? value.name, localName: old.localName ?? value.localName,
          status: conflicts.contains(code) ? "conflicting" : old.status ?? value.status)
      } else {
        indices[code] = result.count
        result.append(value)
      }
    }
    return result
  }
}
