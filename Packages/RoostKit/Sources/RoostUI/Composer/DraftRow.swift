#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import SwiftUI

  /// One draft in every list of drafts (on-device drafts, threads, X drafts, scheduled posts and
  /// the composer's draft picker): up to three lines of its text, then one quiet line saying what
  /// it is and when ("Reply · Photos: 2 · 5 min"), and below that anything under way, such as a
  /// publication's progress. A draft without text shows what it carries, or "Untitled draft", in
  /// the secondary colour.
  struct DraftRow<Accessory: View>: View {
    let text: String?
    let placeholder: Text
    let details: [Text]
    let date: Date?
    var exactDate = false
    @ViewBuilder var accessory: Accessory

    var body: some View {
      VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
        Group {
          if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text(verbatim: text)
          } else {
            placeholder.foregroundStyle(.secondary)
          }
        }
        .lineLimit(3)
        if !details.isEmpty || date != nil {
          HStack(spacing: ReadingStyle.inlineGap) {
            ForEach(Array(details.enumerated()), id: \.offset) { index, detail in
              if index > 0 { separator }
              detail
            }
            if let date {
              if !details.isEmpty { separator }
              ReadingDate(date: date, exact: exactDate, includesTime: exactDate)
            }
          }
          .font(ReadingStyle.metadata).foregroundStyle(.secondary).lineLimit(1)
        }
        accessory
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .multilineTextAlignment(.leading)
    }

    private var separator: some View {
      Text(verbatim: "·").accessibilityHidden(true)
    }
  }

  extension DraftRow where Accessory == EmptyView {
    init(text: String?, placeholder: Text, details: [Text], date: Date?, exactDate: Bool = false) {
      self.init(
        text: text, placeholder: placeholder, details: details, date: date, exactDate: exactDate
      ) { EmptyView() }
    }
  }

  extension DraftRow {
    /// An on-device draft: whether it answers or quotes a post, what it carries, and when it was
    /// saved.
    init(draft: Draft, dated: Bool = true, @ViewBuilder accessory: () -> Accessory) {
      var details: [Text] = []
      if case .reply = draft.target { details.append(Text("Reply")) }
      if case .quote = draft.target { details.append(Text("Quote")) }
      let media = Self.media(draft)
      let hasText = !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      if hasText { details += media }
      self.init(
        text: draft.text,
        placeholder: media.first ?? Text("Untitled draft"),
        details: hasText ? details : details + media.dropFirst(),
        date: dated ? draft.updatedAt : nil, accessory: accessory)
    }

    /// An on-device thread: its first part, how many parts it has and how many are posted.
    init(thread: ThreadDraft, @ViewBuilder accessory: () -> Accessory) {
      var details = [Text("Thread with \(thread.items.count) posts")]
      if !thread.confirmed.isEmpty {
        details.append(Text("\(thread.confirmed.count) of \(thread.items.count) posted"))
      }
      self.init(
        text: thread.items.first?.text, placeholder: Text("Untitled thread"), details: details,
        date: thread.updatedAt, accessory: accessory)
    }

    /// An X draft or scheduled post: what X keeps with it, and when it was saved or will send.
    init(unsent post: UnsentPost, @ViewBuilder accessory: () -> Accessory) {
      var details: [Text] = []
      if let parts = post.content.thread, !parts.isEmpty {
        details.append(Text("Thread with \(parts.count + 1) posts"))
      }
      if post.content.hasMedia || post.content.hasUnknownMedia {
        details.append(Text("Contains X media"))
      }
      if post.kind == .scheduled && post.state != .scheduled {
        details.append(Text("Unknown schedule state"))
      }
      self.init(
        text: post.content.text, placeholder: Text("Post text unavailable"), details: details,
        date: post.executeAt ?? post.savedAt, exactDate: true, accessory: accessory)
    }

    /// What a draft carries, one item per kind of attachment or poll.
    private static func media(_ draft: Draft) -> [Text] {
      let gifs = draft.attachments.filter { $0.isRemote || $0.contentType == "image/gif" }.count
      let videos = draft.attachments.filter { $0.contentType?.hasPrefix("video/") == true }.count
      let photos = draft.attachments.filter {
        !$0.isRemote && $0.contentType?.hasPrefix("image/") == true
          && $0.contentType != "image/gif"
      }.count
      let other = draft.attachments.count - photos - videos - gifs
      var items: [Text] = []
      if photos > 0 { items.append(Text("Photos: \(photos)")) }
      if videos > 0 { items.append(Text("Videos: \(videos)")) }
      if gifs > 0 { items.append(Text("GIFs: \(gifs)")) }
      if other > 0 { items.append(Text("Attachments: \(other)")) }
      if let poll = draft.poll { items.append(Text("Poll: \(poll.choices.count) options")) }
      if draft.videoSource != nil { items.append(Text("Video")) }
      return items
    }
  }

  extension DraftRow where Accessory == EmptyView {
    init(draft: Draft) { self.init(draft: draft) { EmptyView() } }
    init(thread: ThreadDraft) { self.init(thread: thread) { EmptyView() } }
    init(unsent post: UnsentPost) { self.init(unsent: post) { EmptyView() } }
  }
#endif
