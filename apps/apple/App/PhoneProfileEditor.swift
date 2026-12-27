#if os(iOS)
import AlreadyOnCore
import ImageIO
import PhotosUI
import SwiftUI
import UIKit

struct PhoneProfileEditor: View {
    @ObservedObject var model: ViewerModel
    @Environment(\.dismiss) private var dismiss
    @State private var baseline: Draft
    @State private var draft: Draft
    @State private var photo: PhotosPickerItem?
    @State private var imageData: Data?
    @State private var loadingPhoto = false
    @State private var saving = false
    @State private var editingPIN = false
    @State private var removingPIN = false
    @State private var pin = ""
    @State private var confirmPIN = ""
    @State private var message: String?
    @State private var failure: String?

    init(model: ViewerModel, profile: Profile) {
        self.model = model
        let draft = Draft(profile: profile)
        _baseline = State(initialValue: draft)
        _draft = State(initialValue: draft)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Display Name") {
                    TextField("Name", text: $draft.name)
                        .accessibilityIdentifier("profileDisplayName")
                }
                iconSection
                pinSection
                Section("Guide Display") {
                    Picker("Time Format", selection: $draft.guideTimeFormat) {
                        Text("01:00am–02:00am").tag("12h-padded")
                        Text("1:00am–2:00am").tag("12h")
                        Text("22:00–23:00").tag("24h")
                    }
                    .accessibilityIdentifier("profileGuideTimeFormat")
                }
                Section("Audio") {
                    languagePicker("Preferred Audio Language", value: $draft.audioLanguage)
                }
                Section("Subtitles") {
                    languagePicker("Subtitle language", value: $draft.subtitleLanguage)
                    Picker("Subtitles", selection: $draft.subtitleMode) {
                        Text("Always on").tag("always")
                        Text("For other audio").tag("other_audio")
                        Text("Off").tag("off")
                    }
                }
                if let failure {
                    Section { Text(failure).foregroundStyle(.red).accessibilityIdentifier("profileEditError") }
                }
                if let message {
                    Section { Text(message) }
                }
            }
            .disabled(saving || model.isBusy)
            .scrollContentBackground(.hidden)
            .background(ViewerPalette.background)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Profile Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(saving)
                        .accessibilityIdentifier("cancelProfilePreferences")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Changes") { Task { await save() } }
                        .disabled(!canSave)
                        .accessibilityIdentifier("saveProfilePreferences")
                }
            }
            .confirmationDialog("Remove this profile’s PIN?", isPresented: $removingPIN, titleVisibility: .visible) {
                Button("Remove PIN", role: .destructive) { Task { await savePIN(nil) } }
            }
        }
        .interactiveDismissDisabled(saving)
        .task(id: photo) { await loadPhoto(photo) }
        .onChange(of: model.profile.map { Draft(profile: $0) }) { _, latest in
            if let latest { rebase(on: latest) }
        }
    }

    private var iconSection: some View {
        Section("Icon") {
            HStack(spacing: 14) {
                if let imageData, let preview = UIImage(data: imageData) {
                    Image(uiImage: preview)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 54, height: 54)
                        .clipShape(Circle())
                        .accessibilityLabel("Selected icon preview")
                } else {
                    PhoneProfileAvatar(model: model, name: draft.name, icon: draft.icon, size: 54)
                }
                Button("Remove Icon") { selectIcon(nil) }
                    .disabled(draft.icon == nil && imageData == nil)
            }
            PhotosPicker(selection: $photo, matching: .images) {
                Text("Upload Custom Icon")
            }
            if loadingPhoto { ProgressView("Preparing icon") }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 48))], spacing: 8) {
                ForEach(PhoneAvatarPreset.all) { preset in
                    Button { selectIcon(preset.id) } label: {
                        Text(preset.emoji)
                            .font(.system(size: 23))
                            .frame(width: 44, height: 44)
                            .background(preset.color, in: Circle())
                            .overlay {
                                if preset.id == draft.icon && imageData == nil {
                                    Circle().strokeBorder(ViewerPalette.blue, lineWidth: 2)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(preset.id.capitalized))
                    .accessibilityAddTraits(preset.id == draft.icon && imageData == nil ? .isSelected : [])
                }
            }
        }
    }

    private var pinSection: some View {
        Section("PIN") {
            let hasPIN = model.profile?.hasPin == true
            Text(hasPIN ? "PIN is set" : "No PIN set")
            if editingPIN {
                SecureField("New PIN (4–6 digits)", text: $pin)
                    .keyboardType(.numberPad)
                    .onChange(of: pin) { _, value in pin = profilePIN(value) }
                SecureField("Confirm PIN", text: $confirmPIN)
                    .keyboardType(.numberPad)
                    .onChange(of: confirmPIN) { _, value in confirmPIN = profilePIN(value) }
                Button("Save PIN") { Task { await savePIN(pin) } }
                    .disabled(!Profile.isValidPIN(pin) || pin != confirmPIN)
                Button("Cancel PIN Change", action: clearPINForm)
            } else {
                Button(hasPIN ? "Change PIN" : "Set PIN") { editingPIN = true }
                if hasPIN {
                    Button("Remove PIN", role: .destructive) { removingPIN = true }
                }
            }
        }
    }

    private func languagePicker(_ title: String, value: Binding<String>) -> some View {
        let languageCodes = Self.languageCodes.contains(value.wrappedValue) ? Self.languageCodes : Self.languageCodes + [value.wrappedValue]
        return Picker(title, selection: value) {
            ForEach(languageCodes, id: \.self) { code in Text(Self.languageName(code)).tag(code) }
        }
    }

    private static let languageCodes = ["en", "es", "fr", "de", "it", "pt", "ja", "ko", "zh", "ru", "nl", "sv", "da", "no", "fi", "pl", "tr", "ar", "he", "hi", "cs", "el", "hu", "th", "uk"]
        .sorted { ($0 == "en" ? "" : languageName($0)) < ($1 == "en" ? "" : languageName($1)) }

    private static func languageName(_ code: String) -> String {
        Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
    }

    private var canSave: Bool {
        let name = draft.trimmedName
        return !saving && !loadingPhoto && !model.isBusy && !name.isEmpty && name.unicodeScalars.count <= 40 &&
            name.rangeOfCharacter(from: .controlCharacters) == nil &&
            (!draft.patch(from: baseline, includesIcon: imageData == nil).isEmpty || imageData != nil)
    }

    private func selectIcon(_ value: String?) {
        photo = nil
        imageData = nil
        loadingPhoto = false
        draft.icon = value
    }

    private func loadPhoto(_ selection: PhotosPickerItem?) async {
        guard let selection else { return }
        loadingPhoto = true
        failure = nil
        defer { if photo == selection { loadingPhoto = false } }
        do {
            guard let source = try await selection.loadTransferable(type: Data.self),
                  let image = Self.squarePNG(source) else { throw PhotoError.unreadable }
            guard !Task.isCancelled, photo == selection else { return }
            imageData = image
        } catch {
            guard !Task.isCancelled, photo == selection else { return }
            failure = PhotoError.unreadable.localizedDescription
        }
    }

    private static func squarePNG(_ data: Data) -> Data? {
        // Decode a small thumbnail before cropping, so a full-size photo never becomes a full-size bitmap.
        let sourceOptions = [kCGImageSourceShouldCache as String: false]
        let thumbnailOptions: [String: Any] = [kCGImageSourceCreateThumbnailFromImageAlways as String: true,
                                               kCGImageSourceCreateThumbnailWithTransform as String: true,
                                               kCGImageSourceThumbnailMaxPixelSize as String: 256]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else { return nil }
        let side = min(thumbnail.width, thumbnail.height)
        let crop = CGRect(x: CGFloat((thumbnail.width - side) / 2), y: CGFloat((thumbnail.height - side) / 2),
                          width: CGFloat(side), height: CGFloat(side))
        guard let cropped = thumbnail.cropping(to: crop) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let square = CGSize(width: 128, height: 128)
        return UIGraphicsImageRenderer(size: square, format: format).pngData { _ in
            UIImage(cgImage: cropped).draw(in: CGRect(origin: .zero, size: square))
        }
    }

    private func profilePIN(_ value: String) -> String {
        String(decoding: value.utf8.filter { (48...57).contains($0) }.prefix(6), as: UTF8.self)
    }

    private func clearPINForm() {
        editingPIN = false
        pin = ""
        confirmPIN = ""
    }

    private func savePIN(_ value: String?) async {
        guard !saving else { return }
        saving = true
        failure = nil
        message = nil
        clearPINForm()
        defer { saving = false }
        do {
            _ = try await model.saveCurrentProfilePIN(value)
            message = value == nil ? "PIN removed." : "PIN saved."
        } catch is CancellationError {
        } catch {
            failure = error.localizedDescription
        }
    }

    private func save() async {
        guard canSave else { return }
        let photo = imageData
        let patch = draft.patch(from: baseline, includesIcon: photo == nil)
        saving = true
        failure = nil
        message = nil
        defer { saving = false }
        do {
            if !patch.isEmpty {
                let saved = try await model.saveCurrentProfile(patch)
                // A later image upload can fail after the preferences are already saved.
                // Advance the baseline now so the viewer can retry only the image.
                baseline = Draft(profile: saved)
                draft = baseline
            }
            if let photo { _ = try await model.saveCurrentProfileIcon(photo) }
            dismiss()
        } catch is CancellationError {
        } catch {
            failure = error.localizedDescription
        }
    }

    private func rebase(on latest: Draft) {
        // Keep a local edit when a server refresh changes the same field, and
        // adopt other devices' changes for fields the viewer has left untouched.
        if draft.name == baseline.name { draft.name = latest.name }
        if draft.icon == baseline.icon { draft.icon = latest.icon }
        if draft.guideTimeFormat == baseline.guideTimeFormat { draft.guideTimeFormat = latest.guideTimeFormat }
        if draft.audioLanguage == baseline.audioLanguage { draft.audioLanguage = latest.audioLanguage }
        if draft.subtitleMode == baseline.subtitleMode { draft.subtitleMode = latest.subtitleMode }
        if draft.subtitleLanguage == baseline.subtitleLanguage { draft.subtitleLanguage = latest.subtitleLanguage }
        baseline = latest
    }

    private enum PhotoError: LocalizedError {
        case unreadable

        var errorDescription: String? { "Couldn’t read that image." }
    }

    private struct Draft: Equatable {
        var name: String
        var icon: String?
        var guideTimeFormat: String
        var audioLanguage: String
        var subtitleMode: String
        var subtitleLanguage: String

        init(profile: Profile) {
            name = profile.name
            icon = profile.icon
            guideTimeFormat = profile.guideTimeFormat ?? "12h"
            audioLanguage = profile.preferredAudioLanguage
            subtitleMode = profile.effectiveSubtitleMode
            subtitleLanguage = profile.subtitleLanguage ?? "en"
        }

        var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

        func patch(from baseline: Self, includesIcon: Bool) -> ProfilePreferencesPatch {
            var patch = ProfilePreferencesPatch()
            if trimmedName != baseline.name { patch.name = trimmedName }
            if includesIcon, icon != baseline.icon {
                patch.icon = icon.map { .preset($0) } ?? .clear
            }
            if guideTimeFormat != baseline.guideTimeFormat { patch.guideTimeFormat = guideTimeFormat }
            if audioLanguage != baseline.audioLanguage { patch.audioLanguage = audioLanguage }
            if subtitleMode != baseline.subtitleMode { patch.subtitleMode = subtitleMode }
            if subtitleLanguage != baseline.subtitleLanguage { patch.subtitleLanguage = subtitleLanguage }
            return patch
        }
    }
}
#endif
