import Foundation

let rows = (0..<1_500).map { index -> [String: Any] in
  [
    "id_str": "0009007199254740993-\(index)", "text": "Synthetic 中文 post \(index)\nSwiftUI",
    "count": index,
    "user": ["id_str": "SYNTHETIC-\(index)", "name": "Synthetic author"],
    "viewer": ["liked": false, "bookmarked": true], "entities": [], "cursor": NSNull(),
  ]
}
let input = try JSONSerialization.data(
  withJSONObject: ["data": ["entries": rows]], options: .sortedKeys)
let expected = try JSONDecoder().decode(JSONValue.self, from: input)
let parsed = try JSONValue.parse(input)
precondition(parsed == expected)
let clock = ContinuousClock()
func milliseconds(_ duration: Duration) -> Double {
  let components = duration.components
  return Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1_000_000_000_000_000
}
func measure(_ action: () throws -> Void) rethrows -> Double {
  try action()
  var samples: [Double] = []
  for _ in 0..<7 {
    let start = clock.now
    try action()
    samples.append(milliseconds(start.duration(to: clock.now)))
  }
  return samples.sorted()[3]
}
let original = try measure {
  let parsed = try JSONDecoder().decode(JSONValue.self, from: input)
  precondition(parsed == expected)
}
let current = try measure {
  let parsed = try JSONValue.parse(input)
  precondition(parsed == expected)
}
print(
  "JSON payload bytes=\(input.count); original median ms=\(original); current median ms=\(current); ratio=\(original / current)"
)

struct Pending {
  var body = Data()
  let limit = 4 * 1_024 * 1_024
}
let chunk = Data(repeating: 0x61, count: 16_384)
let oldAppend = measure {
  var pending = [1: Pending()]
  for _ in 0..<256 {
    guard var entry = pending[1] else { preconditionFailure() }
    precondition(chunk.count <= entry.limit - entry.body.count)
    entry.body.append(chunk)
    pending[1] = entry
  }
  precondition(pending[1]?.body.count == 4 * 1_024 * 1_024)
}
let newAppend = measure {
  var pending = [1: Pending()]
  for _ in 0..<256 {
    guard let remaining = pending[1].map({ $0.limit - $0.body.count }) else {
      preconditionFailure()
    }
    precondition(chunk.count <= remaining)
    pending[1]?.body.append(chunk)
  }
  precondition(pending[1]?.body.count == 4 * 1_024 * 1_024)
}
print(
  "Transport 4 MB / 16 KB chunks; original median ms=\(oldAppend); current median ms=\(newAppend); ratio=\(oldAppend / newAppend)"
)

// Optional parity corpus. Prints counts only; neither payloads nor decoded values are logged.
for argument in CommandLine.arguments.dropFirst() {
  let root = URL(fileURLWithPath: argument, isDirectory: true)
  guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
    fatalError("Cannot read corpus")
  }
  var accepted = 0
  var rejected = 0
  for case let file as URL in files where file.pathExtension == "json" {
    let data = try Data(contentsOf: file)
    let legacy: JSONValue
    do {
      legacy = try JSONDecoder().decode(JSONValue.self, from: data)
    } catch {
      do {
        _ = try JSONValue.parse(data)
        fatalError("Legacy-rejected corpus member was accepted")
      } catch {
        rejected += 1
        continue
      }
    }
    let parsed = try JSONValue.parse(data)
    precondition(parsed == legacy, "Corpus member changed semantics")
    accepted += 1
  }
  precondition(accepted > 0, "Empty corpus")
  print("Corpus parity: accepted=\(accepted); rejected=\(rejected); mismatches=0")
}
