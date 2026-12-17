// swift-tools-version: 6.2
import PackageDescription

let core: [SwiftSetting] = [
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
  .enableUpcomingFeature("InferIsolatedConformances"),
  .strictMemorySafety(),
  .treatAllWarnings(as: .error),
]

let package = Package(
  name: "RoostKit",
  platforms: [.iOS(.v26), .macOS(.v26)],
  products: [
    .library(
      name: "RoostKit",
      targets: [
        "RoostComposition", "RoostUI", "RoostApplication", "RoostIdentity", "RoostLinks",
        "RoostContracts", "RoostDiagnostics", "RoostCredentials", "RoostDomain",
        "RoostPersistence", "RoostPlatform", "RoostLive", "RoostAppleBridges", "RoostNetworking",
        "RoostText", "RoostProtocol", "RoostMedia", "RoostShare",
      ]),
    .library(name: "RoostSynthetic", targets: ["RoostSynthetic"]),
    // The share extension links only this, so it carries no account, credential or database code.
    .library(name: "RoostShare", targets: ["RoostShare"]),
    // The Safari action extension links only this Foundation-only URL grammar target.
    .library(name: "RoostLinks", targets: ["RoostLinks"]),
  ],
  dependencies: [
    .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1"),
  ],
  targets: [
    // Test-only helpers: no product and no production target depends on this module.
    .target(
      name: "RoostTestSupport",
      dependencies: ["RoostDomain", "RoostIdentity", "RoostNetworking"],
      path: "Tests/RoostTestSupport", resources: [.copy("Fixtures")], swiftSettings: core),
    .target(
      name: "RoostSynthetic",
      dependencies: [
        "RoostComposition", "RoostUI", "RoostApplication", "RoostPlatform", "RoostLive",
        "RoostAppleBridges", "RoostDomain", "RoostIdentity", "RoostMedia", "RoostNetworking",
        "RoostPersistence", "RoostProtocol", "RoostCredentials", "RoostText", "RoostDiagnostics",
        "RoostShare", "RoostContracts",
      ],
      swiftSettings: core + [.defaultIsolation(MainActor.self)]),
    .target(name: "RoostIdentity", swiftSettings: core),
    .target(name: "RoostLinks", dependencies: [], swiftSettings: core),
    .testTarget(
      name: "RoostLinksTests", dependencies: ["RoostLinks", "RoostTestSupport"],
      swiftSettings: core),
    .target(name: "RoostShare", dependencies: ["RoostLinks"], swiftSettings: core),
    .testTarget(
      name: "RoostShareTests", dependencies: ["RoostShare"], swiftSettings: core
    ),
    .target(
      name: "RoostMedia",
      dependencies: ["RoostIdentity", "RoostNetworking", "RoostDomain"],
      swiftSettings: core),
    .testTarget(
      name: "RoostMediaTests",
      dependencies: [
        "RoostMedia", "RoostIdentity", "RoostProtocol", "RoostNetworking", "RoostDomain",
        "RoostTestSupport",
      ],
      resources: [.copy("Fixtures")], swiftSettings: core),
    .target(
      name: "RoostProtocol",
      dependencies: ["RoostDomain", "RoostIdentity", "RoostLinks", "RoostText"],
      swiftSettings: core),
    .testTarget(
      name: "RoostProtocolTests",
      dependencies: ["RoostDomain", "RoostProtocol", "RoostIdentity", "RoostText"],
      resources: [.copy("Fixtures")], swiftSettings: core),
    .target(name: "RoostText", dependencies: ["RoostLinks"], swiftSettings: core),
    .testTarget(
      name: "RoostTextTests", dependencies: ["RoostText", "RoostLinks"], swiftSettings: core),
    .target(
      name: "RoostNetworking",
      dependencies: ["RoostIdentity", "RoostContracts", "RoostCredentials", "RoostDiagnostics"],
      swiftSettings: core),
    .testTarget(
      name: "RoostNetworkingTests",
      dependencies: [
        "RoostNetworking", "RoostIdentity", "RoostContracts", "RoostCredentials",
        "RoostDiagnostics",
      ],
      swiftSettings: core),
    .target(
      name: "RoostPlatform",
      dependencies: [
        "RoostCredentials", "RoostDiagnostics", "RoostDomain", "RoostIdentity", "RoostMedia",
        "RoostNetworking", "RoostPersistence",
      ],
      swiftSettings: core),
    .target(
      name: "RoostApplication",
      dependencies: [
        "RoostDiagnostics", "RoostDomain", "RoostIdentity", "RoostMedia",
        "RoostPersistence", "RoostPlatform", "RoostText",
      ],
      swiftSettings: core),
    .target(
      name: "RoostLive",
      dependencies: [
        "RoostContracts", "RoostDomain", "RoostIdentity",
        "RoostMedia", "RoostNetworking", "RoostPersistence", "RoostPlatform", "RoostProtocol",
        "RoostText",
      ],
      swiftSettings: core),
    .target(
      name: "RoostAppleBridges",
      dependencies: [
        "RoostCredentials", "RoostDiagnostics", "RoostDomain", "RoostIdentity", "RoostMedia",
        "RoostNetworking", "RoostPlatform",
      ],
      swiftSettings: core + [.defaultIsolation(MainActor.self)]),
    .testTarget(
      name: "RoostPlatformTests",
      dependencies: [
        "RoostTestSupport",
        "RoostSynthetic",
        "RoostApplication", "RoostComposition", "RoostPlatform", "RoostLive", "RoostAppleBridges",
        "RoostDomain", "RoostCredentials", "RoostPersistence", "RoostIdentity", "RoostMedia",
        "RoostUI", "RoostProtocol", "RoostNetworking", "RoostContracts", "RoostText",
        "RoostDiagnostics",
      ], resources: [.copy("Fixtures")], swiftSettings: core),
    .target(
      name: "RoostPersistence",
      dependencies: [
        "RoostIdentity", "RoostDomain", "RoostMedia",
        "RoostShare", "RoostDiagnostics",
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: core),
    .testTarget(
      name: "RoostPersistenceTests",
      dependencies: [
        "RoostPersistence", "RoostIdentity", "RoostDomain", "RoostProtocol", "RoostMedia",
        "RoostNetworking", "RoostShare", "RoostText", "RoostDiagnostics",
      ],
      resources: [.copy("Fixtures")], swiftSettings: core),
    .target(
      name: "RoostDomain",
      dependencies: [
        "RoostIdentity", "RoostLinks", "RoostText",
      ],
      swiftSettings: core),
    .testTarget(
      name: "RoostDomainTests",
      dependencies: [
        "RoostDomain", "RoostIdentity", "RoostLinks", "RoostProtocol", "RoostText",
        "RoostTestSupport",
      ],
      swiftSettings: core),
    .target(
      name: "RoostCredentials", dependencies: ["RoostIdentity"], swiftSettings: core),
    .testTarget(
      name: "RoostCredentialsTests", dependencies: ["RoostCredentials", "RoostIdentity"],
      swiftSettings: core),
    .target(name: "RoostDiagnostics", dependencies: ["RoostIdentity"], swiftSettings: core),
    .testTarget(
      name: "RoostDiagnosticsTests", dependencies: ["RoostDiagnostics", "RoostIdentity"],
      swiftSettings: core),
    .target(name: "RoostContracts", dependencies: ["RoostIdentity"], swiftSettings: core),
    .testTarget(
      name: "RoostContractsTests", dependencies: ["RoostContracts", "RoostIdentity"],
      swiftSettings: core),
    .target(
      name: "RoostUI",
      dependencies: [
        "RoostApplication", "RoostIdentity", "RoostLinks", "RoostDomain",
        "RoostPlatform", "RoostAppleBridges", "RoostMedia", "RoostText", "RoostDiagnostics",
      ],
      swiftSettings: core + [.defaultIsolation(MainActor.self)]),
    .target(
      name: "RoostComposition",
      dependencies: [
        "RoostApplication", "RoostAppleBridges", "RoostCredentials", "RoostDiagnostics",
        "RoostDomain", "RoostIdentity", "RoostLive", "RoostMedia",
        "RoostNetworking", "RoostPersistence", "RoostPlatform", "RoostShare", "RoostUI",
      ],
      swiftSettings: core + [.defaultIsolation(MainActor.self)]),
    .testTarget(
      name: "RoostPresentationTests",
      dependencies: [
        "RoostTestSupport",
        "RoostSynthetic",
        "RoostComposition", "RoostUI", "RoostApplication", "RoostMedia", "RoostIdentity",
        "RoostLinks", "RoostDomain", "RoostPlatform", "RoostLive", "RoostAppleBridges",
        "RoostContracts", "RoostDiagnostics", "RoostPersistence", "RoostProtocol", "RoostText",
        "RoostNetworking", "RoostCredentials",
      ],
      swiftSettings: core),
    .testTarget(name: "RoostIdentityTests", dependencies: ["RoostIdentity"], swiftSettings: core),
  ],
  swiftLanguageModes: [.v6]
)
