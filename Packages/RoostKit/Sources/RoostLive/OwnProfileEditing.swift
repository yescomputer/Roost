import CryptoKit
import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostMedia
public import RoostNetworking
public import RoostPersistence
import RoostPlatform
import RoostProtocol

public enum ReviewedProfileEditing {
  public static func fields(_ desired: OwnProfileFields, preserving before: OwnProfileSnapshot)
    throws -> [FormField]
  {
    guard ProfileEditValidation.valid(desired),
      let record = EndpointRegistry.bundled.reviewed(.xRest02Web1)
    else { throw ProfileEditingError.invalidFields }
    var values: [String: JSONValue] = [
      "name": .string(desired.name), "description": .string(desired.bio),
      "location": .string(desired.location),
    ]
    if let birthday = before.birthdate {
      values["birthdate_day"] = .string(String(birthday.day))
      values["birthdate_month"] = .string(String(birthday.month))
      values["birthdate_year"] = .string(String(birthday.year))
      values["birthdate_visibility"] = .string(birthday.visibility)
      values["birthdate_year_visibility"] = .string(birthday.yearVisibility)
    }
    if !desired.website.isEmpty || desired.website != before.fields.website {
      values["url"] = .string(desired.website)
    }
    return try record.variables(adding: values).sorted { $0.key < $1.key }.map { key, value in
      guard let text = value.stringValue else { throw ProfileEditingError.invalidFields }
      return FormField(key, text)
    }
  }
}

public struct LiveOwnProfileEditor: OwnProfileEditing {
  private let sender: LiveRequestSender
  private let journal: ProfileEditJournal
  private let store: TimelineStore
  private let cache: TimelineFileCache
  private let uploads: (any MediaUploadCommands)?
  private let bannerUploads: (any MediaUploadCommands)?
  public let bannerAvailable: Bool
  public let imagesAvailable: Bool
  public let removeBannerAvailable: Bool

  public init(
    context: LiveRequestContext,
    journal: ProfileEditJournal,
    store: TimelineStore,
    cache: TimelineFileCache,
    imageUploads: (any MediaUploadCommands)? = nil,
    imagesAvailable: Bool = false,
    bannerUploads: (any MediaUploadCommands)? = nil,
    bannerAvailable: Bool = false,
    removeBannerAvailable: Bool = false
  ) {
    sender = context.sender
    self.journal = journal
    self.store = store
    self.cache = cache
    uploads = imageUploads
    self.imagesAvailable = imagesAvailable && imageUploads != nil
    self.bannerUploads = bannerUploads
    self.bannerAvailable = bannerAvailable && bannerUploads != nil
    self.removeBannerAvailable = removeBannerAvailable
  }

  public func pending(owner: AccountRef) async throws -> ProfileEditReceipt? {
    try await journal.receipt(owner: owner)
  }

  public func read(username: String, owner: AccountRef) async throws -> OwnProfileSnapshot {
    try await sender.service.validateImageAccess(owner)
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = try ReviewedTimelineCatalog.profile(
        EndpointRegistry.bundled.reviewed(.xgql439Web2), browser: browser,
        maximumRedirectHops: 0, maximumAttempts: 1,
        values: { _ in ["screen_name": .string(username)] }),
      sender.permits(
        profile.endpoint, bearer: profile.bearer,
        transactionIDs: profile.transactionIDs)
    else { throw ProfileEditingError.unavailable }
    let payload = try profile.payload(
      TimelinePageRequest(
        query: EntityLookup.userByUsername(username).queryIdentity(account: owner.id),
        direction: .refresh, cursor: nil))
    let snapshot = try await sender.send(
      profile.endpoint, bearer: profile.bearer,
      transactionIDs: profile.transactionIDs, owner: owner, browser: browser,
      challengePolicy: .stopWithoutReplay,
      record: { outcome("XGQL-439", "read-own-profile", $0, $1) },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, let data = envelope.data else {
          throw ProfileEditingError.unavailable
        }
        return try OwnProfileSnapshot.decode(
          data, owner: owner, username: username,
          profile: profile.normalization)
      })
    try await sender.service.validateImageAccess(owner)
    _ = try await store.applyOwnProfile(snapshot.patch, account: owner)
    return snapshot
  }

  public func save(_ fields: OwnProfileFields, baseline: OwnProfileSnapshot) async throws
    -> ProfileEditResult
  {
    let owner = baseline.owner
    guard ProfileEditValidation.valid(fields) else { throw ProfileEditingError.invalidFields }
    guard try await pending(owner: owner) == nil else { throw ProfileEditingError.uncertain }
    // The editor's baseline is the state being changed; X's acknowledgement confirms the edit.
    let before = baseline
    if fields == before.fields { return ProfileEditResult(snapshot: before, cacheSaved: true) }
    guard let browser = await sender.service.browserProfile(for: owner),
      let record = EndpointRegistry.bundled.reviewed(.xRest02Web1),
      let url = URL(string: record.url)
    else { throw ProfileEditingError.unavailable }
    let endpoint = try record.writeEndpoint(
      url: url, browser: browser, graphQL: false,
      maximumBytes: 1024 * 1024, timeout: "own-profile-edit")
    let bearer: TimelineBearer = record.bearer == .webClient ? .webClient : .none
    let transactionIDs = record.transactionID == .required
    guard sender.permits(endpoint, bearer: bearer, transactionIDs: transactionIDs) else {
      throw ProfileEditingError.unavailable
    }
    let body = try FormEncoder.encode(ReviewedProfileEditing.fields(fields, preserving: before))
    let operation = UUID()
    let dispatched = PostActionDispatch()
    do {
      try await sender.send(
        endpoint, bearer: bearer, transactionIDs: transactionIDs,
        owner: owner, browser: browser,
        challengePolicy: .stopWithoutReplay,
        beforeSend: { [journal, sender] in
          try await sender.service.validateImageAccess(owner)
          _ = try await journal.claim(fields, operation: operation, owner: owner)
        },
        wasDispatched: { dispatched.mark() },
        record: { outcome(record.contractID, "save-own-profile", $0, $1) },
        build: { .post(url, body: body, contentType: "application/x-www-form-urlencoded") },
        decode: { envelope in
          guard envelope.error.transportStatus == 200, let data = envelope.data
          else { throw ProfileEditingError.uncertain }
          try OwnProfileSnapshot.acknowledge(data, owner: owner)
        })
      let result = try await confirm(
        before.changing(fields: fields), operation: operation, owner: owner)
      outcome(record.contractID, "confirm-own-profile", nil, nil)
      return result
    } catch {
      throw try await settle(error, operation: operation, dispatched: dispatched, owner: owner)
    }
  }

  /// Installs an acknowledged state in the shared store and saved profile, then closes the
  /// write's receipt.
  private func confirm(_ after: OwnProfileSnapshot, operation: UUID, owner: AccountRef)
    async throws -> ProfileEditResult
  {
    let value = try await store.applyOwnProfile(after.patch, account: owner)
    var cacheSaved = true
    do { try await cache.saveOwnProfile(value, owner: owner) } catch { cacheSaved = false }
    try await journal.finish(operation: operation, owner: owner)
    return ProfileEditResult(snapshot: after, cacheSaved: cacheSaved)
  }

  /// A write that never left the device releases its receipt, so the form stays editable and
  /// Save can run again. Only a dispatched write without an answer becomes uncertain.
  private func settle(
    _ error: any Error, operation: UUID, dispatched: PostActionDispatch, owner: AccountRef
  ) async throws -> any Error {
    guard try await journal.receipt(owner: owner)?.operation == operation else { return error }
    guard dispatched.dispatched else {
      try await journal.finish(operation: operation, owner: owner)
      return error
    }
    return ProfileEditingError.uncertain
  }

  public func useCurrent(username: String, owner: AccountRef) async throws -> OwnProfileSnapshot {
    let receipt = try await pending(owner: owner)
    let fresh = try await read(username: username, owner: owner)
    let value = try await store.applyOwnProfile(fresh.patch, account: owner)
    try await cache.saveOwnProfile(value, owner: owner)
    if let receipt { try await journal.finish(operation: receipt.operation, owner: owner) }
    return fresh
  }

  /// The upload and update each run once. A durable intent precedes INIT, so an interrupted
  /// upload/update is reviewed through a fresh read rather than automatically repeated.
  public func saveImage(_ change: ProfileImageChange, baseline: OwnProfileSnapshot) async throws
    -> ProfileEditResult
  {
    if case .removeBanner = change { return try await removeBanner(baseline) }
    guard case .photo(let slot, let source) = change,
      slot == .avatar ? imagesAvailable : bannerAvailable,
      let uploads = slot == .avatar ? uploads : bannerUploads
    else { throw ProfileEditingError.unavailable }
    let owner = baseline.owner
    guard try await pending(owner: owner) == nil else { throw ProfileEditingError.uncertain }
    try ProfilePhotoPreparation.validate(source, slot: slot)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let prepared = try PhotoUploadPreparation.prepare(
      source, mediaType: "image/png", directory: directory)
    let file = prepared.file
    let bytes = try Data(contentsOf: file)
    guard !bytes.isEmpty, bytes.count <= ProfilePhotoPreparation.maximumPreparedBytes else {
      throw ProfileEditingError.invalidFields
    }
    var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
    #if os(iOS)
      attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
    #endif
    try FileManager.default.setAttributes(attributes, ofItemAtPath: file.path)
    try ProfilePhotoPreparation.validate(file, slot: slot)
    let before = baseline
    guard let browser = await sender.service.browserProfile(for: owner),
      let record = EndpointRegistry.bundled.reviewed(slot == .avatar ? .xRest03Web1 : .xRest04Web1),
      let url = URL(string: record.url)
    else { throw ProfileEditingError.unavailable }
    let endpoint = try record.writeEndpoint(
      url: url, browser: browser, graphQL: false,
      maximumBytes: 1024 * 1024, timeout: "own-profile-image")
    guard sender.permits(endpoint, bearer: .webClient, transactionIDs: true) else {
      throw ProfileEditingError.unavailable
    }
    let operation = UUID()
    let dispatched = PostActionDispatch()
    _ = try await journal.claimImage(
      before.fields, action: change.action, operation: operation, owner: owner)
    do {
      let media = try await uploads.initialize(
        totalBytes: bytes.count, mediaType: "image/png",
        category: slot == .avatar ? "" : "banner_image", owner: owner)
      try await uploads.append(
        mediaID: media, segmentIndex: 0, segment: file, owner: owner, progress: nil)
      let md5 = Insecure.MD5.hash(data: bytes).lowercaseHex
      // An upload that has not finished processing changed nothing on the profile yet.
      guard try await uploads.finalize(mediaID: media, originalMD5: md5, owner: owner) == .succeeded
      else { throw ProfileEditingError.unavailable }
      let body = try FormEncoder.encode(
        record.variables(adding: ["media_id": .string(media)])
          .sorted { $0.key < $1.key }.map { key, value in
            guard let value = value.stringValue else { throw ProfileEditingError.invalidFields }
            return FormField(key, value)
          })
      // The upload itself is a write the account can see, so the image is uncertain from here.
      dispatched.mark()
      let image: String = try await sender.send(
        endpoint, bearer: .webClient, transactionIDs: true,
        owner: owner, browser: browser,
        challengePolicy: .stopWithoutReplay,
        record: {
          outcome(
            record.contractID, slot == .avatar ? "save-own-avatar" : "save-own-banner", $0, $1)
        },
        build: { .post(url, body: body, contentType: "application/x-www-form-urlencoded") },
        decode: { envelope in
          guard envelope.error.transportStatus == 200, let data = envelope.data else {
            throw ProfileEditingError.uncertain
          }
          try OwnProfileSnapshot.acknowledge(data, owner: owner)
          // The reviewed responses always name the new image; it is the confirmed address.
          guard
            let value = data.at([slot == .avatar ? "profile_image_url_https" : "profile_banner_url"]
            )?.stringValue,
            let address = URL(string: value), (try? ImageVariantResolver.resolve(address)) != nil
          else { throw ProfileEditingError.uncertain }
          return value
        })
      let after = slot == .avatar ? before.changing(avatar: image) : before.changing(banner: image)
      let result = try await confirm(after, operation: operation, owner: owner)
      outcome(
        record.contractID, slot == .avatar ? "confirm-own-avatar" : "confirm-own-banner", nil, nil)
      return result
    } catch {
      throw try await settle(error, operation: operation, dispatched: dispatched, owner: owner)
    }
  }

  private func removeBanner(_ baseline: OwnProfileSnapshot) async throws -> ProfileEditResult {
    guard removeBannerAvailable else { throw ProfileEditingError.unavailable }
    let owner = baseline.owner
    guard try await pending(owner: owner) == nil else { throw ProfileEditingError.uncertain }
    let before = baseline
    if before.banner.isEmpty { return ProfileEditResult(snapshot: before, cacheSaved: true) }
    guard let browser = await sender.service.browserProfile(for: owner),
      let record = EndpointRegistry.bundled.reviewed(.rweb042Web1),
      let url = record.baseURL
    else { throw ProfileEditingError.unavailable }
    let endpoint = try record.writeEndpoint(
      url: url, browser: browser, graphQL: false, maximumBytes: 1024 * 1024,
      timeout: "own-profile-banner-remove")
    guard sender.permits(endpoint, bearer: .webClient, transactionIDs: true) else {
      throw ProfileEditingError.unavailable
    }
    let body = try FormEncoder.encode(
      record.variables().sorted { $0.key < $1.key }.map { key, value in
        guard let text = value.stringValue else { throw ProfileEditingError.invalidFields }
        return FormField(key, text)
      })
    let operation = UUID()
    let dispatched = PostActionDispatch()
    do {
      try await sender.send(
        endpoint, bearer: .webClient, transactionIDs: true, owner: owner, browser: browser,
        challengePolicy: .stopWithoutReplay,
        beforeSend: { [journal, sender] in
          try await sender.service.validateImageAccess(owner)
          _ = try await journal.claimImage(
            before.fields, action: .removeBanner, operation: operation, owner: owner)
        },
        wasDispatched: { dispatched.mark() },
        record: { outcome(record.contractID, "remove-own-banner", $0, $1) },
        build: { .post(url, body: body, contentType: "application/x-www-form-urlencoded") },
        decode: { envelope in
          guard envelope.error.transportStatus == 200, let data = envelope.data else {
            throw ProfileEditingError.uncertain
          }
          try OwnProfileSnapshot.acknowledge(data, owner: owner)
        })
      let result = try await confirm(
        before.changing(banner: ""), operation: operation, owner: owner)
      outcome(record.contractID, "confirm-remove-own-banner", nil, nil)
      return result
    } catch {
      throw try await settle(error, operation: operation, dispatched: dispatched, owner: owner)
    }
  }

  private func outcome(_ contract: String, _ action: String, _ error: (any Error)?, _ status: Int?)
  {
    sender.recordProfileEdit(
      contractID: contract, action: action, failure: error, status: status)
  }
}

extension OwnProfileSnapshot {
  /// The acknowledged state: this snapshot with the written parts replaced. Unchanged parts,
  /// including the birth date, keep the values the editor started from.
  fileprivate func changing(
    fields: OwnProfileFields? = nil, avatar: String? = nil, banner: String? = nil
  ) -> OwnProfileSnapshot {
    let fields = fields ?? self.fields
    let avatar = avatar ?? self.avatar
    let banner = banner ?? self.banner
    var patch = UserPatch(id: self.patch.id, fetchedAt: Date())
    patch.name = .value(fields.name)
    patch.bio = .value(fields.bio)
    patch.location = .value(fields.location)
    patch.website =
      fields.website.isEmpty
      ? .null
      : URL(string: fields.website).map { .value($0) }
        ?? .missing
    patch.avatarURL = URL(string: avatar).map { .value($0) } ?? .missing
    patch.bannerURL = banner.isEmpty ? .null : URL(string: banner).map { .value($0) } ?? .missing
    return OwnProfileSnapshot(
      owner: owner, username: username, fields: fields, birthdate: birthdate, avatar: avatar,
      banner: banner, patch: patch)
  }
}
