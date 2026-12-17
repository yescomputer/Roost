import SwiftUI

/// The header of a page about one news story, Space or broadcast, laid out alike on each: a
/// status line (its symbol and state, then an optional detail after a dot), the title, and what
/// the page adds under it. It scrolls with the page in the reading column and takes no card, as
/// a profile's or a community's header does not.
struct TopicPageHeader<Details: View>: View {
  let status: Text
  let systemImage: String
  /// A live Space or broadcast: the state reads in the primary colour. It is a state, not a link,
  /// so it never takes the accent.
  var live = false
  var detail: Text? = nil
  let title: Text?
  var titleIdentifier: String? = nil
  @ViewBuilder var details: Details

  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.inlineGap) {
        Label {
          status
        } icon: {
          Image(systemName: systemImage)
        }
        .labelStyle(.readingInline)
        .fontWeight(.semibold)
        .foregroundStyle(live ? Color.primary : Color.secondary)
        if let detail {
          Text(verbatim: "·").accessibilityHidden(true)
          detail
        }
      }
      .font(.footnote).foregroundStyle(.secondary)
      .accessibilityElement(children: .combine)
      if let title {
        title.font(Self.titleFont)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityAddTraits(.isHeader)
          .accessibilityIdentifier(titleIdentifier ?? "topic-page-title")
      }
      details
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// One title size for these pages.
  static var titleFont: Font { .title3.weight(.semibold) }
}

/// A heading over a group of rows on these pages, such as a Space's speakers.
struct TopicPageSectionTitle: View {
  let title: Text
  var body: some View {
    title.font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
      .accessibilityAddTraits(.isHeader)
  }
}
