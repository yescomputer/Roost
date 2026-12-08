public import Foundation

public enum MetricReportStatus: Sendable, Equatable {
  case summarized, legacy, unsupportedSummary, unreadable
}

public struct MetricReport: Sendable, Identifiable, Equatable {
  public let id: String
  public let archivedAt: Date?
  public let summary: MetricSummary?
  public let status: MetricReportStatus
}

public struct MetricExport: Sendable {
  public let data: Data
  public let reportCount: Int
  public let omittedCount: Int
}
