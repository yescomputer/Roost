import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostProtocol
import RoostText

/// The tagged-photo, X GIF and Post Video creation shapes through the same request context as
/// every other write. The tagged and Post Video posts use the CreateTweet profile reviewed with
/// those observations; a GIF post keeps the ordinary media profile.
extension LivePostPublisher {
  public func validateIntentPublishing(
    intent: DraftCreationIntent, target: DraftTarget, mediaCount: Int,
    videoSource: DraftVideoSource?, owner: AccountRef
  ) async throws {
    try Task.checkCancellation()
    guard IntentPostIntent.supported(intent), target == .newPost else {
      throw PublishingError.unavailable
    }
    switch intent {
    case .taggedPhotos:
      guard (1...4).contains(mediaCount), videoSource == nil else {
        throw PublishingError.unavailable
      }
      _ = try await configured(owner) { $0.createTaggedMedia(browser: $1) }
    case .remoteGif:
      guard mediaCount == 1, videoSource == nil else { throw PublishingError.unavailable }
      _ = try await configured(owner) { $0.create(browser: $1, version: 12) }
    case .sourceVideo:
      guard mediaCount == 0, let videoSource,
        videoSource.url.host == "x.com", videoSource.url.scheme == "https"
      else { throw PublishingError.unavailable }
      // The source post itself is checked once, with the draft's targets.
      _ = try await configured(owner) { $0.createTaggedMedia(browser: $1) }
    case .plain:
      throw PublishingError.unavailable
    }
  }

  public func createIntent(
    intent: DraftCreationIntent, text: String, target: DraftTarget, media: [PostMediaEvidence],
    videoSource: DraftVideoSource?, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void
  ) async throws -> PostIdentity {
    try await createIntent(
      intent: intent, text: text, target: target, media: media, videoSource: videoSource,
      owner: owner, beforeSend: beforeSend, onDispatched: nil)
  }

  public func createIntent(
    intent: DraftCreationIntent, text: String, target: DraftTarget, media: [PostMediaEvidence],
    videoSource: DraftVideoSource?, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: (@Sendable () -> Void)?
  ) async throws -> PostIdentity {
    guard target == .newPost, IntentPostIntent.supported(intent),
      PostLength.remaining(text) >= 0
    else { throw PublishingError.unavailable }
    var entities: [JSONValue] = []
    var wireText = text
    switch intent {
    case .taggedPhotos:
      guard !media.isEmpty, media.count <= 4, media.allSatisfy({ $0.kind == .photo }),
        media.allSatisfy({ !$0.id.isEmpty }), Set(media.map(\.id)).count == media.count,
        videoSource == nil
      else { throw PublishingError.unavailable }
      for item in media {
        var entity: [String: JSONValue] = ["media_id": .string(item.id)]
        if let people = item.taggedPeople, !people.isEmpty {
          guard people.count <= Self.maximumTaggedPeoplePerPhoto,
            people.allSatisfy({ !$0.userID.isEmpty && !$0.username.isEmpty }),
            Set(people.map(\.userID)).count == people.count
          else { throw PublishingError.unavailable }
          entity["tagged_users"] = .array(people.map { .string($0.userID) })
        }
        entities.append(.object(entity))
      }
    case .remoteGif:
      // The observed GIF create carries one media entry and no tags. Its ALT and provider
      // origin are written by the metadata step.
      guard media.count == 1, let item = media.first, item.kind == .animatedGIF,
        !item.id.isEmpty, videoSource == nil,
        let alt = item.altText, PhotoAltText.remaining(alt) >= 0
      else { throw PublishingError.unavailable }
      entities = [.object(["media_id": .string(item.id)])]
    case .sourceVideo:
      guard media.isEmpty, let videoSource else { throw PublishingError.unavailable }
      wireText = videoSource.compose(text)
    case .plain:
      throw PublishingError.unavailable
    }
    let (profile, browser) = try await configured(owner) {
      intent == .remoteGif ? $0.create(browser: $1, version: 12) : $0.createTaggedMedia(browser: $1)
    }
    let values: [String: JSONValue] = [
      "tweet_text": .string(wireText),
      "media": .object([
        "media_entities": .array(entities), "possibly_sensitive": .bool(false),
      ]),
    ]
    _ = try profile.payload(values)
    try Task.checkCancellation()
    // Tagged people and the source post were checked once, before any upload.
    try await beforeSend()
    return try await send(
      profile, kind: "intent-create", values: values, owner: owner, browser: browser,
      scope: .background, onDispatched: onDispatched
    ) { data in
      guard let result = data.at(["create_tweet", "tweet_results", "result"]),
        let id = (result.at(["tweet"]) ?? result).at(["rest_id"])?.stringValue, !id.isEmpty
      else { throw PublishingError.rejected }
      return PostIdentity(postID: id)
    }
  }

  public func validateIntentTargets(
    intent: DraftCreationIntent, target: DraftTarget, attachments: [DraftAttachment],
    videoSource: DraftVideoSource?, owner: AccountRef
  ) async throws {
    guard target == .newPost else { throw PublishingError.unavailable }
    switch intent {
    case .taggedPhotos:
      let photos = attachments.map { attachment in
        attachment.tags.map { PostMediaTag(userID: $0.user.userID, username: $0.username) }
      }
      try await Self.validateTaggedUsers(
        photos, owner: owner,
        typeahead: LiveTypeaheadSearch(context: context, catalog: ReviewedTypeaheadCatalog()))
    case .sourceVideo:
      guard let videoSource else { throw PublishingError.unavailable }
      try await Self.validateSourcePost(
        videoSource, owner: owner, verifier: mixedVerifier)
    case .remoteGif, .plain:
      break
    }
  }
}

extension ReviewedPublishingCatalog {
  /// The CreateTweet profile reviewed with the tagged-photo and Post Video observations.
  public func createTaggedMedia(browser: BrowserProfile) -> PublishingRequestProfile? {
    try? Self.profile(
      EndpointRegistry.bundled.reviewed(.xgql317Web13), browser: browser)
  }
}

extension LivePostPublisher {
  /// A client-side guard, not an observed cap: X's real limit for people tagged on one photo
  /// was never observed, so a larger set is refused instead of being assumed valid.
  static let maximumTaggedPeoplePerPhoto = 10

  /// The source post is read again before anything is uploaded: it must still exist, belong to
  /// the author the draft names, be public, come from another account, carry exactly one video
  /// and not itself be a Post Video attachment.
  public static func validateSourcePost(
    _ source: DraftVideoSource, owner: AccountRef, verifier: any ThreadPostVerifying
  ) async throws {
    let detail: ThreadPostDetail
    do {
      detail = try await verifier.detail(source.post, owner: owner)
    } catch {
      throw PublishingError.unavailable
    }
    let media = detail.mediaEvidence ?? []
    guard detail.post == source.post, detail.author == source.author,
      detail.author != UserIdentity(userID: owner.id.userID),
      detail.authorProtected == false,
      detail.managementAvailable, detail.communityID == nil,
      detail.quoteEvidence == .null, media.count == 1, media[0].kind == .video,
      media[0].videoSource == nil
    else { throw PublishingError.unavailable }
  }

  /// X's tagging search decides who may be tagged. The cap applies to each photo; a person
  /// tagged on several photos is confirmed by handle once, before any upload. A refused or
  /// unstated eligibility stops the request.
  public static func validateTaggedUsers(
    _ photos: [[PostMediaTag]], owner: AccountRef, typeahead: any TypeaheadSearching
  ) async throws {
    guard photos.contains(where: { !$0.isEmpty }),
      photos.allSatisfy({ $0.count <= maximumTaggedPeoplePerPhoto })
    else { throw PublishingError.unavailable }
    var checked: Set<String> = []
    for person in photos.joined() where checked.insert(person.userID).inserted {
      guard !person.username.isEmpty else { throw PublishingError.unavailable }
      let results: TypeaheadResults
      do {
        results = try await typeahead.typeahead(
          context: .photoTagging, text: "@" + person.username, owner: owner)
      } catch {
        throw PublishingError.unavailable
      }
      guard
        let match = results.users.first(where: {
          $0.id.userID == person.userID
            || $0.username.caseInsensitiveCompare(person.username) == .orderedSame
        }),
        match.id.userID == person.userID, match.mediaTagging == true
      else { throw PublishingError.unavailable }
    }
  }
}
