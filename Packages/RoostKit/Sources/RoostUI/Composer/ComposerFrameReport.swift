#if !DEBUG && canImport(UIKit)
  import SwiftUI

  // Release keeps the composer's frame reports as a no-op in a file of its own: the Debug
  // reporter lives beside the probe sink, and Release inlining would otherwise carry that
  // file's name into the dSYM, which the release check rejects as a Debug harness sentinel.
  extension View {
    func reportComposerFrame(_ identifier: String) -> Self {
      self
    }
  }
#endif
