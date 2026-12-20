#if os(iOS)
import AlreadyOnCore
import SwiftUI

// A PIN belongs to one profile. Replacing this form discards its secure
// field even when the viewer immediately selects a different locked row.
struct PhoneProfiles: View {
    @ObservedObject var model: ViewerModel

    var body: some View {
        if let profile = model.lockedProfile {
            PhoneProfilePIN(model: model, profile: profile)
                .id(profile.id)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                Text("Who’s watching?")
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                if model.profiles.isEmpty && !model.isBusy {
                    Text("No profiles are available for this account.")
                        .foregroundStyle(ViewerPalette.quiet)
                    Button("Refresh Profiles") { Task { await model.reloadProfiles() } }
                        .buttonStyle(PhonePrimaryStyle())
                        .accessibilityIdentifier("refreshProfiles")
                }
                ForEach(model.profiles) { profile in
                    Button {
                        Task { await model.chooseProfile(profile) }
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "person.crop.circle.fill")
                                .font(.title)
                                .foregroundStyle(ViewerPalette.blue)
                            Text(profile.name)
                                .font(.headline)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            if profile.hasPin { Image(systemName: "lock.fill") }
                            Image(systemName: "chevron.right")
                                .font(.footnote.bold())
                                .foregroundStyle(ViewerPalette.quiet)
                        }
                        .padding(16)
                        .background(ViewerPalette.surface, in: RoundedRectangle(cornerRadius: 16))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(profile.name))
                    .accessibilityValue(profile.hasPin ? "PIN required" : "")
                    .accessibilityIdentifier("profile-\(profile.id)")
                }
                Button(role: .destructive) {
                    Task { await model.signOut() }
                } label: {
                    Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityIdentifier("signOut")
            }
            .disabled(model.isBusy)
        }
    }
}

private struct PhoneProfilePIN: View {
    @ObservedObject var model: ViewerModel
    let profile: Profile
    @State private var pin = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Unlock \(profile.name)")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            Text("Enter the 4–6 digit PIN for this profile.")
                .foregroundStyle(ViewerPalette.quiet)
            SecureField("Profile PIN", text: $pin)
                .keyboardType(.numberPad)
                .focused($editing)
                .submitLabel(.go)
                .onSubmit(unlock)
                .phoneField()
                .accessibilityIdentifier("profilePIN")
                .toolbar {
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("Done") { editing = false }
                            .accessibilityIdentifier("dismissKeyboard")
                    }
                }
            Button("Unlock", action: unlock)
                .buttonStyle(PhonePrimaryStyle())
                .disabled(!Profile.isValidPIN(pin))
                .accessibilityIdentifier("unlockProfile")
            Button {
                editing = false
                model.cancelProfilePIN()
            } label: {
                Text("Back to Profiles")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .accessibilityIdentifier("cancelProfilePIN")
        }
        .disabled(model.isBusy)
        #if targetEnvironment(simulator)
        .onAppear {
            if model.seedSyntheticForms {
                pin = ProcessInfo.processInfo.arguments.contains("-SyntheticWrongPIN") ? "0000" : "1234"
            }
        }
        #endif
    }

    private func unlock() {
        guard !model.isBusy, Profile.isValidPIN(pin) else { return }
        editing = false
        let submitted = pin
        pin = ""
        Task { await model.chooseProfile(profile, pin: submitted) }
    }
}
#endif
