import CryptoKit
import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPlatform
import RoostProtocol

/// This upload has no recovery wrapper: a lost upload answer cannot create a second resource.
struct ListBannerUploading: Sendable {
  static let segmentBytes = 512 * 1024
  let sender: LiveRequestSender
  let wait: ProcessingWaitPolicy
  func upload(
    _ file: URL, owner: AccountRef, attempt: ListBannerAttempt,
    validate: @escaping @Sendable () async throws -> Void
  ) async throws -> String {
    try ListBannerPreparation.validate(file)
    let bytes = try Data(contentsOf: file)
    let md5 = Insecure.MD5.hash(data: bytes).lowercaseHex
    let mediaID: String = try await send(
      "INIT",
      values: [
        "total_bytes": String(bytes.count),
        "media_type": "image/png", "media_category": "list_banner_image",
      ], owner: owner,
      before: {
        try await validate()
        try attempt.claim()
      }, dispatched: { attempt.markUploadDispatch() },
      decode: { data in
        guard let id = data?.at(["media_id_string"])?.stringValue, !id.isEmpty,
          id.utf8.count <= 1024
        else { throw PublishingError.rejected }
        return id
      })
    try attempt.checkPersistence()
    try attempt.uploaded(mediaID)
    try await validate()
    for (index, offset) in stride(from: 0, to: bytes.count, by: Self.segmentBytes).enumerated() {
      try await validate()
      try Task.checkCancellation()
      let segment = Data(bytes[offset..<min(bytes.count, offset + Self.segmentBytes)])
      let boundary =
        "----RoostListBanner" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
      let body = try MultipartEncoder.encode(
        [
          MultipartPart(
            name: "media", filename: "blob", contentType: "application/octet-stream", data: segment)
        ], boundary: boundary)
      let file = try attempt.stageTemporary(body)
      do {
        try await send(
          "APPEND", values: ["media_id": mediaID, "segment_index": String(index)],
          body: (file, "multipart/form-data; boundary=" + boundary),
          owner: owner, before: validate, dispatched: { attempt.markUploadDispatch() },
          decode: { _ in () })
        try attempt.cleanupTemporary()
      } catch {
        try attempt.cleanupTemporary()
        throw error
      }
    }
    try attempt.checkPersistence()
    var processing: ProcessingState = try await send(
      "FINALIZE", values: ["media_id": mediaID, "original_md5": md5],
      owner: owner, before: validate, dispatched: { attempt.markUploadDispatch() },
      decode: { data in
        guard let data, data.at(["media_id_string"])?.stringValue == mediaID else {
          throw PublishingError.rejected
        }
        return try LiveMediaUploadCommands.processing(data)
      })
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: wait.deadline)
    while true {
      try attempt.checkPersistence()
      try await validate()
      try Task.checkCancellation()
      switch processing {
      case .succeeded: return mediaID
      case .failed: throw ListBannerError.processing
      case .pending(let hint, _), .inProgress(let hint, _):
        guard clock.now < deadline else { throw ListBannerError.processing }
        try await clock.sleep(until: min(deadline, clock.now.advanced(by: wait.wait(hint: hint))))
        guard clock.now < deadline else { throw ListBannerError.processing }
        processing = try await send(
          "STATUS", values: ["media_id": mediaID], owner: owner, before: validate,
          dispatched: {},
          decode: { data in
            guard let data, data.at(["media_id_string"])?.stringValue == mediaID else {
              throw PublishingError.rejected
            }
            return try LiveMediaUploadCommands.processing(data, required: true)
          })
      }
    }
  }
  private func send<Value: Sendable>(
    _ command: String, values: [String: String], body: (URL, String)? = nil,
    owner: AccountRef, before: @escaping @Sendable () async throws -> Void,
    dispatched: @escaping @Sendable () -> Void,
    decode: @escaping @Sendable (JSONValue?) throws -> Value
  ) async throws -> Value {
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = try ReviewedMediaUploadCatalog.profile(
        EndpointRegistry.bundled.reviewed(command == "STATUS" ? .xMedia01Web3 : .xMedia01Web11),
        browser: browser)
    else { throw ListBannerError.unavailable }
    let url = try profile.address(values.merging(["command": command]) { $1 })
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, owner: owner, browser: browser,
      scope: .background, bodyFile: body?.0, readNotBefore: command == "STATUS" ? .now : nil,
      challengePolicy: .stopWithoutReplay, beforeSend: before, wasDispatched: dispatched,
      record: { failure, status in
        sender.recordMediaUpload(
          contractID: "X-MEDIA-01", command: command, failure: failure, status: status)
      },
      build: {
        var request = URLRequest(url: url)
        request.httpMethod = profile.endpoint.method
        if let body { request.setValue(body.1, forHTTPHeaderField: "Content-Type") }
        return request
      },
      decode: { envelope in
        // FINALIZE answers with any success status (201 observed, 200 also seen).
        let status = envelope.error.transportStatus ?? 0
        let expected =
          command == "INIT"
          ? status == 202
          : command == "APPEND"
            ? status == 204 : command == "FINALIZE" ? (200..<300).contains(status) : status == 200
        guard expected,
          command != "APPEND" || envelope.data == nil,
          envelope.error.serviceErrors.isEmpty, envelope.error.decodeIssues.isEmpty
        else { throw RequestFailure.envelope(envelope.error) }
        return try decode(envelope.data)
      })
  }
}
