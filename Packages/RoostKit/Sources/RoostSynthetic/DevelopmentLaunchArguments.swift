#if DEBUG
  import Foundation
  /// Capture process arguments once. Development helpers share this immutable launch input.
  public nonisolated enum DevelopmentLaunchArguments {
    public static let current = ProcessInfo.processInfo.arguments
  }
#endif
