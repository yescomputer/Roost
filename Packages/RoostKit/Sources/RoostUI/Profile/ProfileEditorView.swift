import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// X's birth date audiences in the interface language. A value X adds later stays as sent.
nonisolated enum BirthdateVisibilityLabel {
  static func text(_ value: String) -> String {
    switch value.lowercased() {
    case "self": String(localized: "Only you")
    case "mutualfollow": String(localized: "You follow each other")
    case "followers": String(localized: "Your followers")
    case "following": String(localized: "People you follow")
    case "public": String(localized: "Public")
    default: value
    }
  }
}

struct ProfileEditorView: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.locale) private var locale
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var model: ProfileEditorModel
  private let images: any ImageLoading
  private let environment: MediaEnvironment
  private enum Field: Hashable { case name, bio, location, website }
  @FocusState private var focused: Field?
  private struct PhotoSheet: Identifiable {
    let slot: ProfileImageSlot
    var id: String { slot.rawValue }
  }
  @State private var photoSheet: PhotoSheet?
  @State private var removingBanner = false
  @State private var confirmingDiscard = false
  init(
    owner: AccountRef, username: String, editor: any OwnProfileEditing, images: any ImageLoading,
    environment: MediaEnvironment
  ) {
    self.images = images
    self.environment = environment
    _model = State(
      initialValue: ProfileEditorModel(owner: owner, username: username, editor: editor))
  }
  var body: some View {
    NavigationStack {
      ReadingForm {
        if model.baseline != nil {
          #if canImport(UIKit)
            if model.avatarAvailable || model.bannerAvailable {
              Section {
                if let baseline = model.baseline {
                  VStack(alignment: .leading, spacing: 0) {
                    if let url = URL(string: baseline.banner),
                      let resource = try? ImageVariantResolver.resolve(url)
                    {
                      MediaPreviewTile(aspectRatio: EntityHeaderMetrics.bannerAspectRatio) {
                        RemoteImage(
                          request: ImageRequest(
                            resource: resource, access: .account(model.owner),
                            environment: environment, maximumDimension: 1000), loader: images,
                          contentMode: .fill)
                      }.accessibilityIdentifier("profile-edit-banner-preview")
                    }
                    ReadingAvatar(
                      url: URL(string: baseline.avatar), owner: model.owner,
                      images: images, environment: environment, diameter: ReadingStyle.profileAvatar
                    )
                    // The ring is the row's own colour, as on the page it is the page's.
                    .padding(EntityHeaderMetrics.pictureRing)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
                    // Over a banner the avatar overlaps its lower edge, as on the page; alone,
                    // it keeps the row's inset from the card's top edge.
                    .padding(
                      .top,
                      baseline.banner.isEmpty
                        ? ReadingStyle.cardInset
                        : -(ReadingStyle.profileAvatar / 2 + EntityHeaderMetrics.pictureRing)
                    )
                    // The row has no inset so the banner reaches the edges; the avatar keeps it.
                    .padding(.leading, ReadingStyle.pageInset)
                    .accessibilityIdentifier("profile-edit-avatar-preview")
                  }.listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 8, trailing: 0))
                }
                if model.avatarAvailable {
                  Button("Edit avatar") {
                    photoSheet = PhotoSheet(slot: .avatar)
                  }
                  .disabled(!model.canEditImages(.avatar)).accessibilityIdentifier(
                    "profile-edit-avatar")
                }
                if model.bannerAvailable {
                  Button("Edit banner") {
                    photoSheet = PhotoSheet(slot: .banner)
                  }
                  .disabled(!model.canEditImages(.banner)).accessibilityIdentifier(
                    "profile-edit-banner")
                  if model.canRemoveBanner {
                    Button("Remove banner", role: .destructive) { removingBanner = true }
                      .accessibilityIdentifier("profile-edit-remove-banner")
                  }
                }
              }
            }
          #endif
          // The four texts form one group, each named above its field; an empty field hints at
          // what goes in it rather than repeating the name.
          Section {
            field("Name", text: model.fields.name, limit: 50, field: .name) {
              TextField("Name", text: $model.fields.name, prompt: Text("Your name")).focused(
                $focused, equals: .name
              )
              .accessibilityIdentifier("profile-edit-name")
            }
            field("Bio", text: model.fields.bio, limit: 160, field: .bio) {
              TextField(
                "Bio", text: $model.fields.bio, prompt: Text("Tell people about yourself"),
                axis: .vertical
              ).lineLimit(3...8).focused(
                $focused, equals: .bio
              ).accessibilityIdentifier("profile-edit-bio")
            }
            field("Location", text: model.fields.location, limit: 30, field: .location) {
              TextField(
                "Location", text: $model.fields.location, prompt: Text("Where you are")
              ).focused(
                $focused, equals: .location
              ).accessibilityIdentifier("profile-edit-location")
            }
            field("Website", text: model.fields.website, limit: 100, field: .website) {
              websiteField.focused($focused, equals: .website)
            }
          } footer: {
            // Why the profile cannot be saved, where every editor says it.
            if !ProfileEditValidation.valid(model.fields), model.canEditFields {
              StatusRow(
                tone: .failure,
                Text("Check the field lengths and enter a complete http or https website address.")
              )
              .accessibilityIdentifier("profile-edit-validation")
            }
          }
          .disabled(!model.canEditFields)
          if let birthdate = model.baseline?.birthdate {
            // X limits birth date changes, so the date and its audiences are shown, not edited.
            Section {
              if let date = ReadingDateFormat.birthday(
                year: birthdate.year, month: birthdate.month, day: birthdate.day, locale: locale)
              {
                Text(verbatim: date).accessibilityIdentifier("profile-birthday-value")
              }
              LabeledContent(
                "Day and month visibility",
                value: BirthdateVisibilityLabel.text(birthdate.visibility))
              LabeledContent(
                "Year visibility", value: BirthdateVisibilityLabel.text(birthdate.yearVisibility))
            } header: {
              Text("Birth date")
            } footer: {
              Text(
                "Birth date editing is unavailable because X limits changes. Your saved date and visibility are preserved."
              ).accessibilityIdentifier("profile-birthday-read-only")
            }
          }
        }
      }
      .accessibilityIdentifier("profile-edit-form")
      .scrollDismissesKeyboard(.interactively)
      // Over the top edge, as other editors' refusals: at the bottom the form's rows showed
      // through the text.
      .pageStatusBars(edge: .top) {
        VStack(spacing: 0) {
          if showsStatus {
            PageStatusBarStack {
              status.frame(maxWidth: .infinity, alignment: .leading).pageStatusBarLayout()
            }
            .transition(.opacity)
          }
        }
      }
      // The bar and the space it takes move in and out together.
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: showsStatus)
      .onChange(of: model.phase) { if model.phase == .saved { focused = nil } }
      .navigationTitle("Edit profile")
      #if canImport(UIKit)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          ModalCloseButton(action: close)
            // Reading the profile never holds the sheet; only a save under way does.
            .disabled(model.phase == .saving).accessibilityIdentifier("profile-edit-cancel")
        }
        ToolbarItem(placement: .confirmationAction) {
          ModalConfirmButton("Save") {
            Task {
              await model.save()
              // Confirmed and stored: the profile behind the sheet already shows it. Anything
              // still to read or do keeps the sheet open.
              if model.phase == .saved, model.cacheSaved, !model.hasUnsavedChanges { dismiss() }
            }
          }
          .disabled(!model.canSave).accessibilityIdentifier("profile-edit-save")
        }
      }
      .interactiveDismissDisabled(model.phase == .saving || model.hasUnsavedChanges)
      .alert(
        "Discard profile changes?", isPresented: $confirmingDiscard
      ) {
        Button("Discard changes", role: .destructive) { dismiss() }
        Button("Keep editing", role: .cancel) {}
      } message: {
        Text("Your unsaved profile changes will be lost.")
      }
      .alert(
        "Remove the banner from your X profile?", isPresented: $removingBanner
      ) {
        Button("Remove banner", role: .destructive) {
          Task { await model.saveImage(.removeBanner) }
        }
        Button("Cancel", role: .cancel) {}
      }
      .task { await model.load() }
      #if canImport(UIKit)
        .sheet(item: $photoSheet) { selection in
          ProfilePhotoEditor(model: model, slot: selection.slot)
        }
      #endif
    }
  }
  private func close() {
    if model.hasUnsavedChanges { confirmingDiscard = true } else { dismiss() }
  }
  /// The field's name is above it, so the empty field shows the shape of an address instead.
  private static let websitePrompt = Text(verbatim: "example.com")
  @ViewBuilder private var websiteField: some View {
    #if canImport(UIKit)
      TextField("Website", text: $model.fields.website, prompt: Self.websitePrompt).keyboardType(
        .URL
      )
      .textInputAutocapitalization(.never).autocorrectionDisabled()
      .accessibilityIdentifier("profile-edit-website")
    #else
      TextField("Website", text: $model.fields.website, prompt: Self.websitePrompt)
        .autocorrectionDisabled()
        .accessibilityIdentifier("profile-edit-website")
    #endif
  }
  /// One text of the profile in the shared editor field, its length counted as X counts it.
  private func field<Input: View>(
    _ title: LocalizedStringKey, text: String, limit: Int, field: Field,
    @ViewBuilder input: () -> Input
  ) -> some View {
    EditorField(
      title: title, count: text.utf16.count, limit: limit, focused: focused == field,
      input: input)
  }
  private var showsStatus: Bool {
    model.phase != .ready && !(model.phase == .saved && model.hasUnsavedChanges)
  }
  @ViewBuilder private var status: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      switch model.phase {
      case .loading: StatusRow(working: Text("Loading profile…"))
      case .ready: EmptyView()
      case .saving: StatusRow(working: Text("Saving profile…"))
      case .saved:
        StatusRow(tone: .success, Text("Profile saved and confirmed"))
          .accessibilityIdentifier("profile-edit-saved")
        if !model.cacheSaved {
          StatusRow(
            tone: .failure, Text("Saved on X. The local profile cache could not be updated."))
        }
      case .changed:
        StatusRow(
          tone: .unknown,
          Text("Your profile changed while you were editing. Reload it before saving."),
          retry: reload)
      case .unavailable:
        StatusRow(
          tone: .failure,
          Text("The profile could not be loaded or saved. Reload it to review the current values."),
          retry: reload)
      case .notSaved:
        StatusRow(
          tone: .failure,
          Text("The profile was not saved. Your edits are kept; try saving again.")
        )
        .accessibilityIdentifier("profile-edit-not-saved")
      case .uncertain:
        StatusRow(
          tone: .unknown,
          Text(
            "The previous save has an unknown result. Read the current profile before starting another edit."
          ))
        Button("Read and use current profile") { Task { await model.useCurrent() } }
          .font(.footnote).accessibilityIdentifier("profile-edit-confirm-current")
      }
    }
  }
  private var reload: RetryAction {
    RetryAction(title: "Reload profile") { Task { await model.load() } }
  }
}
