import Foundation
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostPlatform

nonisolated struct PreparedPostUpload: Sendable {
  let file: URL
  let mediaType: String
  let uploader: MediaUploader
  let durationMilliseconds: Int?
  let segmentBytes: Int
}

extension PublishCoordinator {
  func uploadedGifOrigin(_ attachment: DraftAttachment) -> String? {
    attachment.upload?.gifOrigin?.assetID
  }

  /// The one observed server-pulled GIF shape: INIT with the provider address, then the media
  /// ID is saved on the draft before any create can use it.
  func uploadSourceGif(
    _ draft: Draft, owner: AccountRef,
    progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> Draft {
    guard let index = draft.attachments.firstIndex(where: \.isRemote),
      draft.attachments[index].upload == nil
    else { return draft }
    var current = draft
    let attachment = current.attachments[index]
    guard let gif = attachment.remoteGif, attachment.contentType == "image/gif" else {
      throw PublishFailure(
        stage: .preparing, draft: current, cause: .invalidInput, attachmentID: attachment.id)
    }
    guard let sourceGifs else {
      throw PublishFailure(
        stage: .preparing, draft: current, cause: .unavailable, attachmentID: attachment.id)
    }
    do {
      try await progress?(
        PublishProgress(stage: .uploading, draft: current, attachmentID: attachment.id))
      let mediaID = try await sourceGifs.uploadSourceGif(gif, owner: owner)
      var uploaded = current
      uploaded.attachments[index].upload = UploadedMedia(
        mediaID: mediaID, byteCount: 0, sha256: gif.assetID, uploadedAt: Date(),
        category: category(attachment, .post))
      do {
        current = try await saveForPublish(uploaded, owner: owner, threadRun: nil)
      } catch {
        throw PublishFailure(
          stage: .uploading, draft: current, cause: PublishFailure.classify(error),
          attachmentID: attachment.id)
      }
      try await progress?(
        PublishProgress(stage: .uploading, draft: current, attachmentID: attachment.id))
      return current
    } catch {
      throw PublishFailure(
        stage: .uploading, draft: current, cause: PublishFailure.classify(error),
        attachmentID: attachment.id)
    }
  }

  func uploadAttachments(
    _ draft: Draft, original: Draft, directory preparation: URL, owner: AccountRef,
    threadRun: ThreadRunGrant?,
    progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> Draft {
    let purpose = UploadPurpose.post
    var current = draft
    for index in current.attachments.indices
    where current.attachments[index].upload == nil && !current.attachments[index].isRemote {
      let attachment = current.attachments[index]
      guard let file = try? attachments.url(for: attachment, owner: owner.id),
        let category = category(attachment, purpose)
      else {
        throw PublishFailure(stage: .preparing, draft: current, attachmentID: attachment.id)
      }
      do {
        try await progress?(
          PublishProgress(stage: .uploading, draft: current, attachmentID: attachment.id))
      } catch is CancellationError {
        if current.revision != original.revision {
          throw PublishFailure(
            stage: .preparing, draft: current, cause: .cancelled, attachmentID: attachment.id)
        }
        throw CancellationError()
      } catch {
        throw PublishFailure(
          stage: .preparing, draft: current, cause: PublishFailure.classify(error),
          attachmentID: attachment.id)
      }
      let prepared = try await prepareAttachment(
        attachment, file: file, directory: preparation, current: current, original: original)
      let result = try await uploadPreparedAttachment(
        attachment, prepared: prepared, category: category, current: current, original: original,
        owner: owner, progress: progress)
      var uploaded = current
      uploaded.attachments[index].upload = UploadedMedia(
        mediaID: result.mediaID, byteCount: result.byteCount, sha256: result.sha256,
        uploadedAt: Date(),
        altText: PhotoAltText.normalized(attachment.altText).map { .pending($0) },
        category: result.category,
        warning: attachment.sensitiveWarnings.isEmpty
          ? nil : .pending(attachment.sensitiveWarnings))
      do { current = try await saveForPublish(uploaded, owner: owner, threadRun: threadRun) } catch
      {
        throw PublishFailure(
          stage: .uploading, draft: current, cause: PublishFailure.classify(error),
          attachmentID: attachment.id)
      }
      do {
        try await progress?(
          PublishProgress(stage: .uploading, draft: current, attachmentID: attachment.id))
      } catch {
        throw PublishFailure(
          stage: .uploading, draft: current, cause: PublishFailure.classify(error),
          attachmentID: attachment.id)
      }
    }
    return current
  }

  func prepareAttachment(
    _ attachment: DraftAttachment, file: URL, directory preparation: URL, current: Draft,
    original draft: Draft
  ) async throws -> PreparedPostUpload {
    let preparedFile: URL
    let preparedType: String
    let uploader: MediaUploader
    var durationMilliseconds: Int?
    var segmentBytes = 4 * 1024 * 1024
    do {
      if attachment.contentType == "image/gif", let animatedUploader {
        let prepared = try await AnimatedGIFPreparation.prepare(file, directory: preparation)
        preparedFile = prepared.file
        preparedType = prepared.mediaType
        uploader = animatedUploader
      } else if attachment.contentType?.hasPrefix("video/") == true, let videoUploader {
        let prepared = try await VideoUploadPreparation.prepare(
          file, directory: preparation,
          policy: VideoUploadPreparation.publishingPolicy(), edit: attachment.edit)
        preparedFile = prepared.file
        preparedType = prepared.mediaType
        durationMilliseconds = Int((prepared.durationSeconds * 1000).rounded())
        segmentBytes = min(prepared.byteCount, VideoUploadPreparation.publishingSegmentBytes)
        uploader = videoUploader
      } else {
        let prepared = try PhotoUploadPreparation.prepare(
          file, mediaType: attachment.contentType ?? "application/octet-stream",
          directory: preparation, edit: attachment.edit)
        preparedFile = prepared.file
        preparedType = prepared.mediaType
        uploader = self.uploader
      }
    } catch is CancellationError {
      if current.revision != draft.revision {
        throw PublishFailure(
          stage: .preparing, draft: current, cause: .cancelled, attachmentID: attachment.id)
      }
      throw CancellationError()
    } catch {
      throw PublishFailure(
        stage: .preparing, draft: current, cause: PublishFailure.classify(error),
        attachmentID: attachment.id)
    }
    return PreparedPostUpload(
      file: preparedFile, mediaType: preparedType, uploader: uploader,
      durationMilliseconds: durationMilliseconds, segmentBytes: segmentBytes)
  }

  func uploadPreparedAttachment(
    _ attachment: DraftAttachment, prepared: PreparedPostUpload, category: String, current: Draft,
    original draft: Draft, owner: AccountRef,
    progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> UploadResult {
    let uploader = prepared.uploader
    let purpose = UploadPurpose.post
    let result: UploadResult
    do {
      try await progress?(
        PublishProgress(stage: .uploading, draft: current, attachmentID: attachment.id))
      let captured = current
      let attachmentID = attachment.id
      let request = UploadRequest(
        task: attachment.id, owner: owner, purpose: purpose, file: prepared.file,
        mediaType: prepared.mediaType, category: category, segmentBytes: prepared.segmentBytes,
        durationMilliseconds: prepared.durationMilliseconds)
      let report: @Sendable (UploadProgress) -> Void = { value in
        Task {
          try? await progress?(
            PublishProgress(
              stage: .uploading, draft: captured, upload: value, attachmentID: attachmentID))
        }
      }
      result = try await performUpload(request, uploader: uploader, report: report)
    } catch MediaTaskExecutionError.interrupted(let reason) {
      throw PublishInterruption(draft: current, reason: reason, attachmentID: attachment.id)
    } catch is CancellationError {
      if current.revision != draft.revision {
        throw PublishFailure(
          stage: .uploading, draft: current, cause: .cancelled, attachmentID: attachment.id)
      }
      throw CancellationError()
    } catch {
      throw PublishFailure(
        stage: .uploading, draft: current, cause: PublishFailure.classify(error),
        attachmentID: attachment.id)
    }
    return result
  }

  func performUpload(
    _ request: UploadRequest, uploader: MediaUploader,
    report: @escaping @Sendable (UploadProgress) -> Void
  ) async throws -> UploadResult {
    if let mediaTasks {
      return try await mediaTasks.perform(request.task, owner: request.owner) { update in
        try await uploader.upload(request) { value in
          update(value)
          report(value)
        }
      }
    }
    return try await uploader.upload(request, progress: report)
  }

  /// One metadata write per attachment when its description or content warning changed.
  /// Both values are durably pending before the request; a failure stops before CreateTweet.
  func writeAttachmentMetadata(
    _ draft: Draft, owner: AccountRef, threadRun: ThreadRunGrant?,
    progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> Draft {
    var current = draft
    for index in current.attachments.indices {
      let description = PhotoAltText.normalized(current.attachments[index].altText)
      let warning = current.attachments[index].sensitiveWarnings
      let gif = current.attachments[index].remoteGif
      guard let uploaded = current.attachments[index].upload else { continue }
      let attachmentID = current.attachments[index].id
      let altPending = description.map { uploaded.altText != .confirmed($0) } ?? false
      let warningPending = !warning.isEmpty && uploaded.warning != .confirmed(warning)
      let gifPending =
        gif != nil
        && (altPending
          || uploaded.gifOrigin
            != gif.map { UploadedGifOrigin(provider: $0.provider, assetID: $0.assetID) })
      guard altPending || warningPending || gifPending else { continue }
      guard let metadata else {
        throw PublishFailure(stage: .metadata, draft: current, attachmentID: attachmentID)
      }
      do {
        try Task.checkCancellation()
        try await progress?(
          PublishProgress(stage: .metadata, draft: current, attachmentID: attachmentID))
        var pending = current
        if let description { pending.attachments[index].upload?.altText = .pending(description) }
        if !warning.isEmpty { pending.attachments[index].upload?.warning = .pending(warning) }
        if let gif {
          pending.attachments[index].upload?.gifOrigin = UploadedGifOrigin(
            provider: gif.provider, assetID: gif.assetID)
        }
        current = try await saveForPublish(pending, owner: owner, threadRun: threadRun)
        if let gif {
          try await metadata.setGifMetadata(
            altText: description,
            origin: UploadedGifOrigin(provider: gif.provider, assetID: gif.assetID),
            mediaID: uploaded.mediaID, owner: owner)
        } else {
          try await metadata.setMetadata(
            altText: description, warning: warning, mediaID: uploaded.mediaID, owner: owner)
        }
        var confirmed = current
        if let description {
          confirmed.attachments[index].upload?.altText = .confirmed(description)
        }
        if !warning.isEmpty {
          confirmed.attachments[index].upload?.warning = .confirmed(warning)
        }
        current = try await saveForPublish(confirmed, owner: owner, threadRun: threadRun)
        try await progress?(
          PublishProgress(stage: .metadata, draft: current, attachmentID: attachmentID))
      } catch {
        throw PublishFailure(
          stage: .metadata, draft: current, cause: PublishFailure.classify(error),
          attachmentID: attachmentID)
      }
    }
    return current
  }

  func prepareChoiceImages(
    _ draft: Draft, poll: DraftPoll, cards: any ChoiceImagePollCardCreating,
    directory: URL, owner: AccountRef,
    progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> [PreparedChoiceImageUpload] {
    let current = draft
    var prepared: [PreparedChoiceImageUpload] = []
    do {
      guard try await drafts.draft(draft.id, owner: owner) == draft else {
        throw DraftError.changed
      }
      try await publisher.validate(.choiceImagePoll, owner: owner)
      try await cards.validateChoiceImageCard(
        labels: poll.choices.map(\.label), durationMinutes: poll.durationMinutes, owner: owner)
      try await progress?(PublishProgress(stage: .preparing, draft: current))
      for choice in poll.choices {
        try Task.checkCancellation()
        guard let image = choice.image else { throw PublishingError.unavailable }
        let source = try attachments.url(for: image, owner: owner.id)
        prepared.append(
          try ChoiceImageUploadPreparation.prepare(
            source, mediaType: image.contentType, directory: directory))
      }
    } catch is CancellationError { throw CancellationError() } catch {
      throw PublishFailure(stage: .preparing, draft: current, cause: PublishFailure.classify(error))
    }
    return prepared
  }

  func uploadChoiceImage(
    _ image: PreparedChoiceImageUpload, index: Int, current supplied: Draft, original draft: Draft,
    uploader: MediaUploader, owner: AccountRef,
    progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> Draft {
    var current = supplied
    guard var attachment = current.poll?.choices[index].image else {
      throw PublishFailure(stage: .preparing, draft: current)
    }
    let prior = attachment.upload
    if prior?.category != ChoiceImageUploadPreparation.category || prior?.sha256 != image.sha256
      || prior?.byteCount != image.byteCount
    {
      if prior != nil {
        attachment.upload = nil
        var invalidated = current
        invalidated.updateAttachment(attachment)
        do { current = try await drafts.save(invalidated, owner: owner) } catch {
          throw PublishFailure(
            stage: .preparing, draft: current, cause: PublishFailure.classify(error))
        }
      }
      do {
        try Task.checkCancellation()
        guard try await drafts.draft(current.id, owner: owner) == current else {
          throw DraftError.changed
        }
        try await progress?(
          PublishProgress(stage: .uploading, draft: current, attachmentID: attachment.id))
        let request = UploadRequest(
          task: attachment.id, owner: owner, purpose: .post, file: image.file,
          mediaType: ChoiceImageUploadPreparation.mediaType,
          category: ChoiceImageUploadPreparation.category, segmentBytes: image.byteCount)
        let captured = current
        let attachmentID = attachment.id
        let report: @Sendable (UploadProgress) -> Void = { value in
          Task {
            try? await progress?(
              PublishProgress(
                stage: .uploading, draft: captured, upload: value, attachmentID: attachmentID))
          }
        }
        let result = try await performUpload(request, uploader: uploader, report: report)
        guard result.owner == owner, result.task == attachment.id,
          result.category == ChoiceImageUploadPreparation.category,
          result.sha256 == image.sha256, result.byteCount == image.byteCount
        else { throw PublishingError.unavailable }
        attachment.upload = UploadedMedia(
          mediaID: result.mediaID, byteCount: result.byteCount,
          sha256: result.sha256, uploadedAt: Date(), category: result.category)
        var uploaded = current
        uploaded.updateAttachment(attachment)
        current = try await drafts.save(uploaded, owner: owner)
        do { try await uploader.acknowledge(result) } catch {
          Diagnostics(category: .persistence).record(
            .uploadReceiptCleanupFailed, cause: PublishFailure.classify(error))
        }
        try await progress?(
          PublishProgress(stage: .uploading, draft: current, attachmentID: attachment.id))
      } catch MediaTaskExecutionError.interrupted(let reason) {
        throw PublishInterruption(draft: current, reason: reason, attachmentID: attachment.id)
      } catch is CancellationError {
        if current.revision != draft.revision {
          throw PublishFailure(
            stage: .uploading, draft: current, cause: .cancelled, attachmentID: attachment.id)
        }
        throw CancellationError()
      } catch {
        throw PublishFailure(
          stage: .uploading, draft: current, cause: PublishFailure.classify(error),
          attachmentID: attachment.id)
      }
    }
    return current
  }

  func uploader(for attachment: DraftAttachment) -> MediaUploader {
    if attachment.contentType == "image/gif", let animatedUploader { return animatedUploader }
    if attachment.contentType?.hasPrefix("video/") == true, let videoUploader {
      return videoUploader
    }
    return uploader
  }
}
