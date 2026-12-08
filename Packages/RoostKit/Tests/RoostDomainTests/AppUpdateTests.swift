import Foundation
import RoostDomain
import Testing

struct AppUpdateTests {
  @Test func appVersionParsesAndComparesSemantically() throws {
    let v10 = try #require(AppVersion("1.0"))
    let v100 = try #require(AppVersion("v1.0.0"))
    let v101 = try #require(AppVersion("V1.0.1"))
    let v12 = try #require(AppVersion("1.2"))
    let v110 = try #require(AppVersion("1.10"))
    let v1171 = try #require(AppVersion("V1.17.1"))
    let beta = try #require(AppVersion("1.17.1-beta.1"))
    let beta2 = try #require(AppVersion("1.17.1-beta.2"))

    #expect(v10 == v100)
    #expect(v10 < v101)
    #expect(v101 < v12)
    #expect(v12 < v110)
    #expect(v110 < v1171)
    #expect(beta < beta2)
    #expect(beta2 < v1171)
    #expect(v1171.displayTag == "V1.17.1")
    #expect(v10.displayTag == "V1.0")
  }

  @Test func appVersionRejectsInvalidStrings() {
    for raw in ["", "   ", "v", "V", "1..0", "1.a", "1.0-", "1.0-alpha..1", "1.2.3.4.5.6.7"] {
      #expect(AppVersion(raw) == nil)
    }
  }

  @Test func metadataExposesRepositoryURL() {
    #expect(
      AppUpdateMetadata.repositoryURL.absoluteString == "https://github.com/yescomputer/Roost")
    #expect(AppUpdateMetadata.repositoryOwner == "yescomputer")
    #expect(AppUpdateMetadata.repositoryName == "Roost")
  }
}
