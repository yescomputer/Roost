import Foundation

public enum SourceHTML {
  /// Display-only extraction. Never invokes a browser, HTML renderer, or remote resource load.
  public static func displayText(_ source: String) -> String {
    let characters = Array(source)
    var index = 0
    var output = ""
    var suppressed: String?
    while index < characters.count {
      if characters[index] == "<", index + 1 < characters.count,
        characters[index + 1].isLetter || ["/", "!"].contains(characters[index + 1])
      {
        var end = index + 1
        var quote: Character?
        while end < characters.count {
          let character = characters[end]
          if let current = quote {
            if character == current { quote = nil }
          } else if character == "\"" || character == "'" {
            quote = character
          } else if character == ">" {
            break
          }
          end += 1
        }
        if end < characters.count {
          let inside = String(characters[(index + 1)..<end]).trimmingCharacters(
            in: .whitespacesAndNewlines)
          let closing = inside.hasPrefix("/")
          let name = inside.drop(while: { $0 == "/" }).prefix(while: { $0.isLetter }).lowercased()
          if !name.isEmpty || inside.hasPrefix("!") {
            if ["script", "style"].contains(name) {
              if closing && suppressed == name {
                suppressed = nil
              } else if !closing && suppressed == nil {
                suppressed = name
              }
            }
            if suppressed == nil && ["br", "p", "div"].contains(name) { output += " " }
            index = end + 1
            continue
          }
        } else {
          if suppressed == nil { output += String(characters[index...]) }
          break
        }
      }
      if suppressed == nil { output.append(characters[index]) }
      index += 1
    }
    return decodeEntitiesOnce(output).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Plain text whose only markup is its character references, such as "R&amp;D".
  public static func decodeEntitiesOnce(_ text: String) -> String {
    let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "]
    let chars = Array(text)
    var output = ""
    var index = 0
    while index < chars.count {
      if chars[index] == "&", let end = chars[(index + 1)...].prefix(12).firstIndex(of: ";") {
        let key = String(chars[(index + 1)..<end])
        var replacement = named[key]
        if key.hasPrefix("#") {
          let hex = key.lowercased().hasPrefix("#x")
          if let number = UInt32(key.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10),
            let scalar = UnicodeScalar(number)
          {
            replacement = String(scalar)
          }
        }
        if let replacement {
          output += replacement
          index = end + 1
          continue
        }
      }
      output.append(chars[index])
      index += 1
    }
    return output
  }
}
