import Foundation
import SwiftUI

struct PostLinkDragModifier: ViewModifier {
  let link: URL?
  @ViewBuilder func body(content: Content) -> some View {
    if let link {
      content.draggable(link)
    } else {
      content
    }
  }
}
