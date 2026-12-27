#if os(iOS)
import AlreadyOnCore
import Foundation
import SwiftUI

// The guide session verifies the active admin and target ownership before every write.
struct PhoneManagedProfiles: View {
    @ObservedObject var model: ViewerModel
    @State private var editor: EditorSelection?
    @State private var confirmation: Confirmation?
    @State private var working = false
    @State private var failure: String?
    @State private var notice: String?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Button {
                    failure = nil
                    editor = EditorSelection(profile: nil)
                } label: {
                    Label("Add Profile", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .frame(minHeight: 42)
                        .foregroundStyle(.white)
                        .background(ViewerPalette.blue, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("addManagedProfile")

                if let failure { ViewerBanner(message: failure) }
                if let notice {
                    Text(notice)
                        .font(.callout)
                        .foregroundStyle(ViewerPalette.quiet)
                        .accessibilityIdentifier("managedProfileNotice")
                }
                ForEach(sortedProfiles) { profile in
                    profileRow(profile)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("managed-profile-\(profile.id)")
                    Rectangle().fill(ViewerPalette.raised).frame(height: 1)
                        .accessibilityHidden(true)
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 16)
        }
        .disabled(working || model.isBusy)
        .task { await refresh() }
        .refreshable { await refresh() }
        .sheet(item: $editor) { selection in
            ManagedProfileEditor(profile: selection.profile,
                                 isLastAdmin: selection.profile.map(isLastAdmin) ?? false,
                                 save: perform)
        }
        .alert(item: $confirmation) { value in
            switch value {
            case .delete(let profile) where isLastAdmin(profile):
                return Alert(
                    title: Text("Delete Profile"), message: Text("At least one Admin profile must remain."),
                    dismissButton: .default(Text("OK"))
                )
            case .delete(let profile):
                return Alert(
                    title: Text("Delete Profile"),
                    message: Text("Delete \(profile.name)? This removes its preferences and viewing history."),
                    primaryButton: .destructive(Text("Delete")) { Task { await confirm(.delete(id: profile.id)) } },
                    secondaryButton: .cancel()
                )
            case .resetPIN(let profile):
                return Alert(
                    title: Text("Reset Profile PIN"), message: Text("Remove the PIN for \(profile.name)?"),
                    primaryButton: .destructive(Text("Reset PIN")) { Task { await confirm(.resetPIN(id: profile.id)) } },
                    secondaryButton: .cancel()
                )
            }
        }
    }

    private var sortedProfiles: [Profile] {
        model.profiles.sorted {
            let ordering = $0.name.localizedCaseInsensitiveCompare($1.name)
            return ordering == .orderedSame ? $0.id < $1.id : ordering == .orderedAscending
        }
    }

    private func isLastAdmin(_ profile: Profile) -> Bool {
        profile.role == "admin" && model.profiles.filter { $0.role == "admin" }.count == 1
    }

    private func profileRow(_ profile: Profile) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                PhoneProfileAvatar(model: model, name: profile.name, icon: profile.icon)
                Text(profile.name)
                    .font(.headline.bold())
            }
            let role = profile.role == "admin" ? "Admin" : "Viewer"
            let audience = ManagedProfileEditor.audienceLabel(profile.guideAudienceTier)
            let pinStatus = profile.hasPin ? "PIN Set" : "No PIN"
            Text("\(role) / \(audience) / \(pinStatus)")
                .foregroundStyle(ViewerPalette.quiet)
                .font(.body)
            HStack(spacing: 8) {
                rowAction("Edit \(profile.name)", icon: "pencil", id: "editManagedProfile-\(profile.id)") {
                    failure = nil
                    editor = EditorSelection(profile: profile)
                }
                rowAction("Delete \(profile.name)", icon: "trash", id: "deleteManagedProfile-\(profile.id)") {
                    failure = nil
                    confirmation = .delete(profile)
                }
                if profile.hasPin {
                    rowAction("Reset PIN for \(profile.name)", icon: "lock.fill", id: "resetManagedProfilePIN-\(profile.id)") {
                        failure = nil
                        confirmation = .resetPIN(profile)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rowAction(_ label: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.title3.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier(id)
    }

    private func refresh() async {
        do {
            try await model.loadManagedProfiles()
        } catch is CancellationError {
        } catch {
            failure = error.localizedDescription
        }
    }

    private func perform(_ action: ManagedProfileAction) async throws {
        guard !working, !model.isBusy else { throw CancellationError() }
        working = true
        failure = nil
        notice = nil
        defer { working = false }
        try await model.applyManagedProfileAction(action)
        notice = action.successMessage
    }

    private func confirm(_ action: ManagedProfileAction) async {
        do {
            try await perform(action)
        } catch is CancellationError {
        } catch {
            failure = action.errorMessage(for: error)
        }
    }

    private struct EditorSelection: Identifiable {
        let profile: Profile?
        var id: Int64 { profile?.id ?? 0 }
    }

    private enum Confirmation: Identifiable {
        case delete(Profile)
        case resetPIN(Profile)

        var id: String {
            switch self {
            case .delete(let profile): "delete-\(profile.id)"
            case .resetPIN(let profile): "reset-pin-\(profile.id)"
            }
        }
    }
}

private struct ManagedProfileEditor: View {
    let profile: Profile?
    let isLastAdmin: Bool
    let save: (ManagedProfileAction) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var role: String
    @State private var audienceTier: String
    @State private var saving = false
    @State private var failure: String?

    init(profile: Profile?, isLastAdmin: Bool, save: @escaping (ManagedProfileAction) async throws -> Void) {
        self.profile = profile
        self.isLastAdmin = isLastAdmin
        self.save = save
        _name = State(initialValue: profile?.name ?? "")
        _role = State(initialValue: profile?.role ?? "viewer")
        _audienceTier = State(initialValue: profile?.guideAudienceTier ?? "adult")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .accessibilityIdentifier("managedProfileName")
                    Picker("Role", selection: $role) {
                        Text("Admin").tag("admin")
                        Text("Viewer").tag("viewer")
                    }
                    .accessibilityIdentifier("managedProfileRole")
                    Picker("Audience", selection: $audienceTier) {
                        ForEach(["young_child", "teen", "adult"], id: \.self) { tier in
                            Text(Self.audienceLabel(tier)).tag(tier)
                        }
                    }
                    .accessibilityIdentifier("managedProfileAudience")
                } footer: {
                    if !name.isEmpty && !validName {
                        Text("Enter a name of 1–40 characters without control characters.")
                    } else if isLastAdmin {
                        Text("At least one Admin profile must remain.")
                    }
                }
                if let failure { Section { ViewerBanner(message: failure) } }
            }
            .disabled(saving)
            .scrollContentBackground(.hidden)
            .background(ViewerPalette.background)
            .navigationTitle(profile == nil ? "Add Profile" : "Edit Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(saving)
                        .accessibilityIdentifier("cancelManagedProfile")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(profile == nil ? "Create" : "Save Changes") { Task { await submit() } }
                        .disabled(!canSave)
                        .accessibilityIdentifier("saveManagedProfile")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(saving)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var validName: Bool {
        !trimmedName.isEmpty && trimmedName.unicodeScalars.count <= 40 &&
            trimmedName.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private var canSave: Bool {
        guard !saving, validName, !isLastAdmin || role == "admin" else { return false }
        guard let profile else { return true }
        return trimmedName != profile.name || role != profile.role || audienceTier != profile.guideAudienceTier
    }

    private func submit() async {
        guard canSave else { return }
        let action: ManagedProfileAction
        if let profile {
            action = .edit(id: profile.id, name: trimmedName == profile.name ? nil : trimmedName,
                           role: role == profile.role ? nil : role,
                           audienceTier: audienceTier == profile.guideAudienceTier ? nil : audienceTier)
        } else {
            action = .create(name: trimmedName, role: role, audienceTier: audienceTier)
        }
        failure = nil
        saving = true
        defer { saving = false }
        do {
            try await save(action)
            dismiss()
        } catch is CancellationError {
        } catch {
            failure = action.errorMessage(for: error)
        }
    }

    static func audienceLabel(_ tier: String) -> String {
        switch tier {
        case "adult": "Unrestricted"
        case "teen": "Teen"
        default: "Kids"
        }
    }
}

private extension ManagedProfileAction {
    var successMessage: String {
        switch self {
        case .create: "Profile created."
        case .edit: "Profile saved."
        case .delete: "Profile deleted."
        case .resetPIN: "Profile PIN reset."
        }
    }

    func errorMessage(for error: Error) -> String {
        guard let reply = error as? ServerError else { return error.localizedDescription }
        switch (reply.status, self) {
        case (403, _): return "Select an Admin profile to manage settings."
        case (409, .create): return "Choose a unique profile name and check the account’s profile limit."
        case (409, .edit): return "Choose a unique profile name and keep at least one Admin profile."
        case (409, .delete): return "At least one Admin profile must remain."
        default: return reply.localizedDescription
        }
    }
}
#endif
