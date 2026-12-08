public enum MediaDuration {
  public static func remainingLabel(milliseconds: Int?, elapsedSeconds: Double?) -> String? {
    guard let milliseconds, milliseconds > 0 else { return nil }
    guard let elapsedSeconds, elapsedSeconds.isFinite, elapsedSeconds >= 0 else {
      return label(milliseconds: milliseconds)
    }
    let elapsed = elapsedSeconds * 1000
    if elapsed >= Double(milliseconds) { return "0:00" }
    let remaining = milliseconds - Int(elapsed)
    return remaining == 0 ? "0:00" : label(milliseconds: remaining)
  }
  public static func label(milliseconds: Int?) -> String? {
    guard let milliseconds, milliseconds > 0 else { return nil }
    let seconds = milliseconds / 1000 + (milliseconds % 1000 == 0 ? 0 : 1)
    if seconds >= 3600 {
      return "\(seconds / 3600):\(padded(seconds / 60 % 60)):\(padded(seconds % 60))"
    }
    return "\(seconds / 60):\(padded(seconds % 60))"
  }
  private static func padded(_ value: Int) -> String { value < 10 ? "0\(value)" : String(value) }
}
