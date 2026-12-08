import Foundation
public import RoostDomain
public import RoostIdentity

public enum SnoozeCatalogError: Error, Sendable, Equatable {
  case malformed, serviceFailed, duplicateValue, oversized
}

/// The observed SnoozeTagsSheetQuery response. Unknown groups are outside Topic scope.
public enum SnoozeTopicCatalog {
  /// A captured GraphQL envelope, before ResponseDecoder extracts its data field.
  public static func parse(_ response: JSONValue) throws(SnoozeCatalogError) -> [SnoozeTopic] {
    if let errors = response.at(["errors"])?.arrayValue, !errors.isEmpty { throw .serviceFailed }
    guard let data = response.at(["data"]) else { throw .malformed }
    return try parseData(data)
  }

  /// The data root provided by Roost's request pipeline after GraphQL error validation.
  public static func parseData(_ data: JSONValue) throws(SnoozeCatalogError) -> [SnoozeTopic] {
    guard let groups = data.at(["viewer_v2", "timeline_filters"])?.arrayValue else {
      throw .malformed
    }
    guard groups.count <= 32 else { throw .oversized }
    var topics: [SnoozeTopic] = []
    var values: Set<String> = []
    for group in groups {
      guard group.at(["filter_type"])?.stringValue == "Topic" else { continue }
      guard let filters = group.at(["filters"])?.arrayValue else { throw .malformed }
      guard filters.count <= 128, topics.count + filters.count <= 128 else { throw .oversized }
      for filter in filters {
        guard let value = filter.at(["value"])?.stringValue, !value.isEmpty,
          let label = filter.at(["label"])?.stringValue,
          !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw .malformed }
        // The icon only decorates the topic; a topic without one is still offered.
        let icon = filter.at(["icon_name"])?.stringValue ?? ""
        guard value.utf8.count <= 1024, label.utf8.count <= 4096, icon.utf8.count <= 128 else {
          throw .oversized
        }
        guard values.insert(value).inserted else { throw .duplicateValue }
        topics.append(SnoozeTopic(id: value, label: label, iconName: icon))
      }
    }
    return topics
  }
}
