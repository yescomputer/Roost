import Foundation
public import RoostDomain
public import RoostIdentity

public enum PollCardCreationError: Error, Sendable, Equatable { case unconfirmed }

extension PollCardCreation {
  /// The observed REST body is the root object, not a GraphQL data envelope.
  public static func decode(_ body: JSONValue, httpStatus: Int) throws(PollCardCreationError)
    -> PollCardCreation
  {
    guard httpStatus == 200, body.objectValue != nil, body.at(["status"]) == .string("OK"),
      [nil, .null, .array([])].contains(body.at(["errors"])),
      [nil, .null].contains(body.at(["error"])),
      let uri = body.at(["card_uri"])?.stringValue,
      uri.hasPrefix("card://"), uri.count > 7, uri.utf8.count <= 2048,
      !uri.unicodeScalars.contains(where: {
        CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0)
      })
    else { throw .unconfirmed }
    return PollCardCreation(cardURI: uri)
  }
}
