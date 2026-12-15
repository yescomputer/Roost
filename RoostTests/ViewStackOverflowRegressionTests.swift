import Foundation
import Observation
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import SwiftUI
import Testing
import UIKit

@testable import RoostComposition
@testable import RoostPersistence
@testable import RoostUI

#if DEBUG
  @testable import RoostSynthetic

  private actor StackRegressionSecrets: SecretStore {
    private var values: [SecretKey: Data] = [:]
    func read(_ key: SecretKey) -> Data? { values[key] }
    func replace(_ key: SecretKey, expected: Data?, value: Data?) throws {
      guard values[key] == expected else { throw SecretStoreError.changed }
      values[key] = value
    }
  }

  @MainActor private final class StackRegressionWebContexts: WebContextStore {
    var contexts: Set<UUID> = []
    func identifiers() -> [UUID] { Array(contexts) }
    func remove(_ contextID: UUID) { contexts.remove(contextID) }
  }

  @MainActor @Observable private final class DynamicTypeHolder {
    var size: DynamicTypeSize = .large
  }

  private struct RootProbeHost: View {
    let model: ApplicationModel
    let dynamicType: DynamicTypeHolder
    var body: some View {
      RoostRootView(model: model)
        .environment(\.dynamicTypeSize, dynamicType.size)
    }
  }

  @Suite(.serialized) @MainActor struct ViewStackOverflowRegressionTests {
    @Test(.timeLimit(.minutes(1)))
    func postLoginReadingShellAndTimelineRenderWithinDeviceMainThreadStackBudget() async throws {
      let scene = try #require(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previous = scene.keyWindow

      let persistence = try await PersistenceActor.open(inMemory: true)
      let base = URL.temporaryDirectory.appendingPathComponent("Roost-stack-\(UUID())")
      try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
      defer {
        try? FileManager.default.removeItem(at: base)
      }

      let attachmentsDir = base.appendingPathComponent("attachments")
      let dataRoot = try ApplicationSupportRoot.temporaryForTesting(attachmentsDir)
      let attachmentStore = AttachmentStore(root: attachmentsDir, gated: true)
      let contexts = StackRegressionWebContexts()
      let service = AccountService(
        persistence: persistence, vault: CredentialVault(store: StackRegressionSecrets()),
        pointer: ActiveAccountPointer.inMemory(), webContexts: contexts,
        ownsAllWebContexts: false, attachments: attachmentStore,
        durableReceipts: DurableAccountReceipts(root: dataRoot))
      try await service.start()
      let lease = try await service.beginLogin(target: nil)
      contexts.contexts.insert(lease.contextID)
      let candidate = try WebIdentity.candidate(
        cookies: [
          CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
          CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com"),
          CookieRecord(name: "twid", value: "u%3D100101", domain: ".x.com"),
        ],
        profile: BrowserProfile(
          userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime),
        at: #require(URL(string: "https://x.com/home")))
      try await service.completeLogin(candidate, lease: lease)

      let snapshot = try #require(service.current)
      let owner = try #require(snapshot.accounts.first?.reference)
      let configuration = try DevelopmentReadingConfiguration.synthetic(
        service: service, root: base.appendingPathComponent("cache"),
        attachmentsRoot: base.appendingPathComponent("attachments"), reposts: true)
      let requests = try ReadingAssemblyRequests(service: service, configuration: configuration)
      await requests.synchronize(snapshot)
      let preferences = PreferencesModel(store: PreferenceStore(persistence: persistence))
      await preferences.loadDevice()
      let options = ReadingAssemblyOptions(
        attachmentsRoot: attachmentsDir, dataRoot: dataRoot, configuration: configuration,
        mediaSaveDirectory: base.appendingPathComponent("saves"),
        sharedAttachmentStore: attachmentStore)
      let environment = try ReadingEnvironment(
        persistence: persistence, service: service, root: base.appendingPathComponent("cache"),
        preferences: preferences,
        options: options, requestAssembly: requests)
      await environment.synchronize(snapshot)

      var maxStackBySurface: [String: Int] = [:]
      let probeSink = DebugProbeSink(viewStackDepth: { surface, bytes in
        maxStackBySurface[surface] = max(maxStackBySurface[surface] ?? 0, bytes)
      })

      weak var discardedNavigation: SceneNavigation?
      weak var discardedController: UIViewController?
      func presentShell() async throws {
        let navigation = SceneNavigation()
        discardedNavigation = navigation
        navigation.bind(owner)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
        let host = UIHostingController(
          rootView: ReadingShell(
            account: owner, service: service, features: environment, navigation: navigation,
            synthetic: true, managingAccounts: .constant(false)
          )
          .transformEnvironment(\.readingDiagnostics) { $0.debugProbeSink = probeSink }
          .environment(\.scenePhase, .active))
        discardedController = host
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
          window.isHidden = true
          window.rootViewController = nil
          previous?.makeKey()
        }

        try await waitForNativeFrame {
          host.view.layoutIfNeeded()
          return maxStackBySurface["TimelinePageView.HostedCell"] != nil
            && maxStackBySurface["TimelinePostView.postContent"] != nil
        }

        // Open the account drawer beside the tabs, push Settings, and push a post detail page
        // through ReadingShell.destination so both Home and detail UIKit hosted-cell paths are measured.
        navigation.presentDrawer()
        try await nextNativeFrame()
        host.view.layoutIfNeeded()
        navigation.open(.route(.settings))
        try await nextNativeFrame()
        host.view.layoutIfNeeded()
        navigation.open(.route(.post(PostIdentity(postID: "800001"))))
        try await waitForNativeFrame {
          host.view.layoutIfNeeded()
          return maxStackBySurface["TimelinePageView.HostedCell"] != nil
            && maxStackBySurface["TimelinePostView.postContent"] != nil
        }
      }
      try await presentShell()

      let hostedCellBytes = try #require(maxStackBySurface["TimelinePageView.HostedCell"])
      let postContentBytes = try #require(maxStackBySurface["TimelinePostView.postContent"])
      // Embedded iOS allocates a 1,008 KiB (1,032,192-byte) main-thread stack, unlike the 8 MiB
      // Simulator host stack. Keep peak view evaluation under a quarter of that device budget.
      let budget = 256 * 1024
      #expect(maxStackBySurface["TimelinePageView.LazyVStack"] == nil)
      #expect(hostedCellBytes < budget)
      #expect(postContentBytes < budget)

      // Discarding a window must release its navigation stack and the shell's action closures.
      do {
        try await waitForNativeFrame { discardedNavigation == nil }
      } catch {
        Issue.record(
          "Dismissed shell kept its navigation. Controller alive \(discardedController != nil)")
        throw error
      }
      #expect(discardedNavigation == nil)
    }

    /// Guards F4: `RoostRootView` must apply `.readingTypography` inside its `.readingDisplay`
    /// environment injection so both in-app `ReadingTextSize` changes and accessibility Dynamic
    /// Type scaling reach `TimelinePostView` rather than being reset to 17 / 15 / 13 defaults.
    @Test @MainActor
    func roostRootViewPropagatesReadingTypographyAndAccessibilityDynamicType() async throws {
      let scene = try #require(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previous = scene.windows.first(where: \.isKeyWindow)

      var observed: (body: Double, name: Double, metadata: Double)?
      let namespace = UUID()
      var config = ApplicationConfiguration()
      config.namespaceID = namespace
      config.usesSyntheticLogin = true
      config.reading = { service, cacheRoot, dataDir in
        try DevelopmentReadingConfiguration.synthetic(
          service: service, root: cacheRoot, attachmentsRoot: dataDir, reposts: true)
      }
      config.afterReady = { _, service in
        let lease = try? await service.beginLogin(target: nil)
        guard let lease else { return }
        if let candidate = try? WebIdentity.candidate(
          cookies: [
            CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
            CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com"),
            CookieRecord(name: "twid", value: "u%3D100101", domain: ".x.com"),
          ],
          profile: BrowserProfile(
            userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime),
          at: URL(string: "https://x.com/home")!)
        {
          try? await service.completeLogin(candidate, lease: lease)
        }
      }
      config.debugProbeSink = DebugProbeSink(readingTypography: { body, name, metadata in
        observed = (body, name, metadata)
      })

      let model = ApplicationModel(configuration: config)
      let dynamicType = DynamicTypeHolder()
      let window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
      let host = UIHostingController(
        rootView: RootProbeHost(model: model, dynamicType: dynamicType)
          .environment(\.scenePhase, .active))
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKey()
        try? FileManager.default.removeItem(
          at: URL.applicationSupportDirectory.appendingPathComponent(
            "Roost-UI-Tests/\(namespace.uuidString)"))
        try? FileManager.default.removeItem(
          at: URL.cachesDirectory.appendingPathComponent("Roost-UI-Tests/\(namespace.uuidString)"))
      }

      try await waitForNativeFrame(timeout: .seconds(15)) {
        host.view.layoutIfNeeded()
        return model.state == .ready && observed != nil
      }
      let baseline = try #require(observed)
      #expect(baseline.body == 17 && baseline.name == 15 && baseline.metadata == 13)

      // Switch in-app reading text size to `.larger` and verify typography scales up.
      observed = nil
      model.preferences?.set(.textSize, value: ReadingTextSize.larger.rawValue)
      try await waitForNativeFrame(timeout: .seconds(10)) {
        host.view.layoutIfNeeded()
        return observed.map { $0.body > baseline.body } == true
      }
      let larger = try #require(observed)
      #expect(larger.body > baseline.body)
      #expect(larger.name > baseline.name)
      #expect(larger.metadata > baseline.metadata)

      // Reset to `.standard` and switch Dynamic Type to accessibility Extra Large.
      observed = nil
      model.preferences?.set(.textSize, value: ReadingTextSize.standard.rawValue)
      dynamicType.size = .accessibility2
      try await waitForNativeFrame(timeout: .seconds(10)) {
        host.view.layoutIfNeeded()
        return observed.map { $0.body > baseline.body } == true
      }
      let accessible = try #require(observed)
      #expect(accessible.body > baseline.body)
      #expect(accessible.name > baseline.name)
      #expect(accessible.metadata > baseline.metadata)
    }
  }
#endif
