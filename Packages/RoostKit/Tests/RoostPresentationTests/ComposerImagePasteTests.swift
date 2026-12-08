import Foundation
import Testing
import UniformTypeIdentifiers

@testable import RoostUI

struct ComposerImagePasteTests {
  @Test func budgetRespectsRemainingSlotsAndCanAddGate() {
    let open = ComposerImageImportBudget(maximumCount: 4, currentCount: 1, canAddAttachment: true)
    #expect(open.remainingSlots == 3)
    #expect(open.accepts(incomingCount: 3))
    #expect(!open.accepts(incomingCount: 4))
    #expect(!open.accepts(incomingCount: 0))

    let blocked = ComposerImageImportBudget(
      maximumCount: 4, currentCount: 0, canAddAttachment: false)
    #expect(blocked.remainingSlots == 0)
    #expect(!blocked.accepts(incomingCount: 1))
  }

  @Test func preferredImageUTISelectsPortableRasterOverGenericAndRejectsText() {
    let selected = ComposerImageImportBudget.preferredImageTypeIdentifier(
      among: [UTType.plainText.identifier, UTType.tiff.identifier, UTType.png.identifier])
    #expect(selected == UTType.png.identifier)

    let jpegFallback = ComposerImageImportBudget.preferredImageTypeIdentifier(
      among: [UTType.heic.identifier, UTType.jpeg.identifier])
    #expect(jpegFallback == UTType.jpeg.identifier)

    let nonImage = ComposerImageImportBudget.preferredImageTypeIdentifier(
      among: [UTType.plainText.identifier, UTType.url.identifier])
    #expect(nonImage == nil)
  }
}
