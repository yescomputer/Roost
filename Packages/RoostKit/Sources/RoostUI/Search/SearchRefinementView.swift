import RoostDomain
import RoostIdentity
import SwiftUI

struct SearchRefinementView: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.dynamicTypeSize) private var dynamicType
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State var draft: SearchRefinement
  let owner: AccountRef
  let source: (any SearchLanguageReading)?
  let apply: (SearchRefinement, String) -> Void
  @State private var languages: SearchLanguagesModel
  /// `languages` is the account's list kept by the search page, so reopening the sheet does
  /// not read it again.
  init(
    draft: SearchRefinement, owner: AccountRef, source: (any SearchLanguageReading)?,
    languages: SearchLanguagesModel? = nil,
    apply: @escaping (SearchRefinement, String) -> Void
  ) {
    _draft = State(initialValue: draft)
    self.owner = owner
    self.source = source
    self.apply = apply
    if let languages, languages.owner == owner {
      _languages = State(initialValue: languages)
    } else {
      _languages = State(initialValue: SearchLanguagesModel(owner: owner))
    }
  }
  @FocusState private var focusedField: String?
  @State private var since = Date().addingTimeInterval(-30 * 86_400)
  @State private var until = Date()
  /// Builds the query; the body evaluates it once and hands the value to its parts.
  private var result: Result<String, SearchRefinement.Validation> {
    do {
      var available = Set(
        languages.owner == owner ? languages.values.filter(\.selectable).map(\.code) : [])
      // A language chosen earlier stays usable while the list is still being read.
      if languages.values.isEmpty, !languages.failed { available.insert(draft.languageCode) }
      return .success(try draft.query(availableLanguages: available))
    } catch let failure as SearchRefinement.Validation {
      return .failure(failure)
    } catch { return .failure(.empty) }
  }
  var body: some View {
    let result = result
    return NavigationStack {
      ReadingForm {
        Section {
          field(
            "All of these words", text: $draft.term, id: "search-refinement-term",
            prompt: "Separate words with spaces")
          field(
            "This exact phrase", text: $draft.exactPhrase, id: "search-exact-phrase",
            prompt: "Matches the whole phrase")
          field(
            "Any of these words", text: $draft.anyWords, id: "search-any-words",
            prompt: "Matches at least one word")
          field(
            "None of these words", text: $draft.excludedWords, id: "search-excluded-words",
            prompt: "Leaves out posts with these words")
          field(
            "These hashtags", text: $draft.hashtags, id: "search-hashtags",
            prompt: "e.g. #photography")
        } header: {
          Text("Words")
        } footer: {
          Text("Searches X. Results depend on what X makes available to this account.")
        }
        Section("Language") {
          Picker("Language", selection: $draft.languageCode) {
            Text("Any language").tag("")
            ForEach(languages.values) { value in
              Text(value.localName ?? value.name ?? value.code).tag(value.code).disabled(
                !value.selectable)
            }
          }.accessibilityIdentifier("search-language")
          if languages.loading { StatusRow(working: Text("Loading languages…")) }
          if languages.failed {
            StatusRow(
              tone: .failure, Text("Languages are unavailable. Retry or choose Any language."),
              retry: RetryAction(disabled: source == nil, identifier: "search-language-retry") {
                Task { await languages.load(owner: owner, source: source) }
              })
          }
        }
        Section {
          field(
            "From these accounts", text: $draft.author, id: "search-author", prompt: "e.g. username"
          )
          field(
            "To these accounts", text: $draft.recipient, id: "search-recipient",
            prompt: "e.g. username")
          field(
            "Mentioning these accounts", text: $draft.mentioning, id: "search-mentioning",
            prompt: "e.g. username")
        } header: {
          Text("Accounts")
        } footer: {
          Text("Enter usernames, with or without @.")
        }
        Section("Search filters") {
          Toggle("Only replies", isOn: $draft.repliesOnly).accessibilityIdentifier(
            "search-replies-only")
          Toggle("Only posts with links", isOn: $draft.linksOnly).accessibilityIdentifier(
            "search-links-only")
          Picker("Posts from", selection: $draft.peopleYouFollow) {
            Text("Anyone").tag(false)
            Text("People you follow").tag(true)
          }.accessibilityIdentifier("search-people-filter")
        }
        Section("Engagement") {
          field(
            "Minimum replies", text: $draft.minimumReplies, id: "search-minimum-replies",
            prompt: "e.g. 10", numeric: true)
          field(
            "Minimum likes", text: $draft.minimumLikes, id: "search-minimum-likes",
            prompt: "e.g. 10", numeric: true)
          field(
            "Minimum reposts", text: $draft.minimumReposts, id: "search-minimum-reposts",
            prompt: "e.g. 10", numeric: true)
        }
        // Each date is one row: its name, then the compact date once it is on, then its switch.
        Section("Dates") {
          dateRow(
            "From date",
            isOn: Binding(
              get: { draft.since != nil }, set: { draft.since = $0 ? since : nil })
          ) {
            DatePicker("From date", selection: $since, displayedComponents: .date)
              .accessibilityIdentifier("search-since")
              .onChange(of: since) { draft.since = since }
          }
          dateRow(
            "Before date",
            isOn: Binding(
              get: { draft.until != nil }, set: { draft.until = $0 ? until : nil })
          ) {
            DatePicker("Before date", selection: $until, displayedComponents: .date)
              .accessibilityIdentifier("search-until")
              .onChange(of: until) { draft.until = until }
          }
        }
      }
      .scrollDismissesKeyboard(.interactively)
      .environment(\.calendar, Calendar(identifier: .gregorian))
      .environment(\.timeZone, TimeZone(secondsFromGMT: 0)!)
      .pageStatusBars(edge: .top) {
        if case .failure(let failure) = result, failure != .empty {
          PageStatusBar(tone: .failure, status(failure))
            .accessibilityIdentifier("search-refinement-error")
        }
      }
      .navigationTitle("Advanced search")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          // The filters only shape this search, so closing discards them without asking.
          ModalCloseButton { dismiss() }
            .accessibilityIdentifier("search-refinement-cancel")
        }
        ToolbarItem(placement: .confirmationAction) {
          ModalConfirmButton("Search") {
            if case .success(let query) = result {
              apply(draft, query)
              dismiss()
            }
          }
          .disabled({ if case .failure = result { true } else { false } }())
          .accessibilityIdentifier("search-refinement-submit")
        }
      }
      .onAppear {
        since = draft.since ?? Date().addingTimeInterval(-30 * 86_400)
        until = draft.until ?? Date()
      }
      .task(id: owner) { await languages.loadIfNeeded(owner: owner, source: source) }
      .onDisappear { languages.stop() }
    }
  }
  /// The reason, after the name of the field it is about: the field may be scrolled away.
  private func status(_ failure: SearchRefinement.Validation) -> Text {
    guard let field = draft.field(of: failure) else { return Text(message(failure)) }
    let name = Text(title(field))
    let reason = Text(message(failure))
    return Text("\(name)\(DatedText.separator)\(reason)")
  }
  private func title(_ field: SearchRefinement.Field) -> LocalizedStringKey {
    switch field {
    case .term: "All of these words"
    case .exactPhrase: "This exact phrase"
    case .anyWords: "Any of these words"
    case .excludedWords: "None of these words"
    case .hashtags: "These hashtags"
    case .author: "From these accounts"
    case .recipient: "To these accounts"
    case .mentioning: "Mentioning these accounts"
    case .minimumReplies: "Minimum replies"
    case .minimumLikes: "Minimum likes"
    case .minimumReposts: "Minimum reposts"
    }
  }
  private func message(_ failure: SearchRefinement.Validation) -> LocalizedStringKey {
    switch failure {
    case .invalidAuthor:
      "Use an X username with letters, numbers or underscores, up to 15 characters."
    case .invalidDates: "The start date must be earlier than the end date."
    case .conflictingOperators, .invalidLiteral:
      "This value contains unsafe quotes, backslashes or control characters."
    case .invalidHashtag: "Use hashtags with letters, numbers or underscores."
    case .invalidLanguage: "Choose an available language."
    case .invalidNumber: "Use a whole number of 0 or more."
    case .empty: "Enter a search or choose a filter."
    }
  }
  private func dateRow<DateControl: View>(
    _ title: LocalizedStringKey, isOn: Binding<Bool>, @ViewBuilder picker: () -> DateControl
  ) -> some View {
    HStack(spacing: ReadingStyle.columnSpacing) {
      Text(title)
      Spacer(minLength: ReadingStyle.columnSpacing)
      if isOn.wrappedValue {
        picker().labelsHidden().datePickerStyle(.compact).transition(.opacity)
      }
      // The date comes in beside the switch as it turns on.
      Toggle(title, isOn: isOn.animation(ReadingStyle.motion(reduced: reduceMotion)))
        .labelsHidden()
    }
  }

  private func field(
    _ title: LocalizedStringKey, text: Binding<String>, id: String,
    prompt: LocalizedStringKey, numeric: Bool = false
  ) -> some View {
    // At accessibility sizes the name goes above a full-width field, so neither has to wrap
    // or shrink to share the row.
    let stacked = dynamicType.isAccessibilitySize
    let layout =
      stacked
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
      : AnyLayout(HStackLayout(spacing: 12))
    return layout {
      Text(title)
      TextField(title, text: text, prompt: Text(prompt))
        .multilineTextAlignment(stacked ? .leading : .trailing)
        .focused($focusedField, equals: id)
        .autocorrectionDisabled()
        .submitLabel(.done)
        .onSubmit { focusedField = nil }
        #if os(iOS)
          .textInputAutocapitalization(.never)
          .keyboardType(numeric ? .numberPad : .default)
        #endif
        .accessibilityIdentifier(id)
    }
    .padding(.horizontal, ReadingStyle.pageInset)
    .padding(.vertical, stacked ? 8 : 0)
    .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
    .contentShape(Rectangle())
    .onTapGesture { focusedField = id }
    .listRowInsets(EdgeInsets())
  }
}
