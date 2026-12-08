#if DEBUG
  import Foundation
  nonisolated enum WebLoginValidationEndpoint {
    static func url(port: UInt16) -> URL {
      URL(string: "https://127.0.0.1:\(port)/login")!
    }
  }
#endif
