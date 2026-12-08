public import RoostDomain
public import RoostIdentity

extension ExploreLocation {
  public static func decode(_ data: JSONValue) throws -> [Self] {
    guard let rows = data.arrayValue, rows.count <= 4096 else { throw ExploreError.incomplete }
    var result: [Self] = []
    var seen: [String: Self] = [:]
    for row in rows {
      guard let id = row.at(["place_id"])?.stringValue, ExploreWire.identifier(id),
        id != "0", !id.contains(","),
        let name = row.at(["name"])?.stringValue, !name.isEmpty
      else { throw ExploreError.incomplete }
      // The kind of place only labels it; an unnamed kind is empty.
      let type = row.at(["location_type"])?.stringValue ?? ""
      let value = Self(id: id, name: name, type: type)
      if let old = seen[id] {
        guard old == value else { throw ExploreError.conflict }
      } else {
        seen[id] = value
        result.append(value)
      }
    }
    return result
  }
}
