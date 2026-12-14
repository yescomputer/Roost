import Foundation
import RoostIdentity
import Testing

struct FailureCategoryTests {
  @Test func standardFailuresKeepCancellationOwnershipNetworkAndStorageSeparate() {
    #expect(FailureCategory.classify(CancellationError()) == .cancelled)
    #expect(FailureCategory.classify(OwnershipError.superseded) == .superseded)
    #expect(FailureCategory.classify(URLError(.timedOut)) == .timeout)
    #expect(FailureCategory.classify(URLError(.notConnectedToInternet)) == .offline)
    #expect(FailureCategory.classify(URLError(.dnsLookupFailed)) == .nameResolution)
    #expect(FailureCategory.classify(URLError(.serverCertificateUntrusted)) == .tls)
    #expect(FailureCategory.classify(CocoaError(.fileWriteOutOfSpace)) == .storage)
  }

  @Test func arbitraryErrorMessagesPathsAndUserInfoCannotEnterTheEncodedCategory() throws {
    let failure = NSError(
      domain: NSCocoaErrorDomain, code: CocoaError.fileWriteOutOfSpace.rawValue,
      userInfo: [
        NSFilePathErrorKey: "/PRIVATE-PATH", NSLocalizedDescriptionKey: "PRIVATE-BODY",
        NSURLErrorFailingURLErrorKey: URL(string: "https://fixture.invalid/PRIVATE-TOKEN")!,
      ])
    let value = FailureCategory.classify(failure)
    let encoded = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    #expect(encoded == "\"storage\"")
    let unknown = NSError(domain: "PRIVATE-DOMAIN", code: 123, userInfo: failure.userInfo)
    #expect(FailureCategory.classify(unknown) == .unknown)
  }
}
