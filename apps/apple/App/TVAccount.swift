#if os(tvOS)
import AlreadyOnCore
import SwiftUI

// Account and profile PINs are separate challenges. Keep each secret local
// to its own form and leave credential validation to the shared client.
struct TVSignIn: View {
    @ObservedObject var model: ViewerModel
    @State private var username = ""
    @State private var pin = ""
    @State private var rejectedAttempts = 0
    @FocusState private var focus: Field?
    private enum Field { case username, pin, signIn }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Sign in to \(model.serverName)").font(.largeTitle.bold())
            Text("Use your account username and its 6–12 digit TV pairing PIN from AlreadyOn web settings.")
                .foregroundStyle(ViewerPalette.quiet)
            TextField("Username", text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: .username)
                .accessibilityIdentifier("username")
                .onSubmit { focus = .pin }
            SecureField("TV pairing PIN", text: $pin)
                .focused($focus, equals: .pin)
                .accessibilityIdentifier("tvPIN")
                .accessibilityHint(Text(model.error ?? ""))
                // Finishing remote keyboard entry returns focus to the explicit sign-in action.
                .onSubmit { focus = .signIn }
                .onChange(of: pin) { _, value in
                    let normalized = ServerClient.normalizedTVPIN(value)
                    if normalized != value { pin = normalized }
                }
            VStack(alignment: .leading, spacing: 18) {
                Button("Sign In", action: signIn)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("signIn")
                    .focused($focus, equals: .signIn)
                    .disabled(!canSignIn)
                Button("Change Server", action: model.returnToServer)
                    .accessibilityIdentifier("changeServer")
                    .buttonStyle(.bordered)
            }
        }
        .disabled(model.isBusy)
        .defaultFocus($focus, rejectedAttempts == 0 ? .username : .pin)
        .task(id: rejectedAttempts) {
            // The form is disabled during sign-in. Wait for the error banner
            // and the re-enabled field to enter the same focus layout.
            guard rejectedAttempts > 0 else { return }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            if !model.isBusy && model.stage == .signIn { focus = .pin }
        }
        .onExitCommand {
            if !model.isBusy { model.returnToServer() }
        }
        #if targetEnvironment(simulator)
        .onAppear {
            if model.seedSyntheticForms {
                username = "viewer"
                pin = ProcessInfo.processInfo.arguments.contains("-SyntheticWrongAccountPIN") ? "000000" : "123456"
            }
        }
        #endif
    }

    private var canSignIn: Bool {
        !model.isBusy && ServerClient.validTVLogin(username: username, pin: pin)
    }

    private func signIn() {
        guard canSignIn else { return }
        let account = username
        let submitted = pin
        pin = ""
        Task {
            await model.signIn(username: account, pin: submitted)
            if model.stage == .signIn { rejectedAttempts += 1 }
        }
    }
}

// Keep the return destination alive while the prompt replaces the picker.
struct TVProfiles: View {
    @ObservedObject var model: ViewerModel
    @State private var returnProfileID: Int64?

    var body: some View {
        if let profile = model.lockedProfile {
            ProfilePINForm(model: model, profile: profile) {
                returnProfileID = profile.id
                model.cancelProfilePIN()
            }
            .id(profile.id)
        } else {
            ProfilePicker(model: model, returnProfileID: returnProfileID)
        }
    }
}

private struct ProfilePicker: View {
    @ObservedObject var model: ViewerModel
    let returnProfileID: Int64?
    @FocusState private var focusedProfile: Int64?

    private var initialProfileID: Int64? {
        model.profiles.first(where: { $0.id == returnProfileID })?.id ?? model.profiles.first?.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Who’s watching?").font(.largeTitle.bold())
            if model.profiles.isEmpty && !model.isBusy {
                Text("No profiles are available for this account.").foregroundStyle(ViewerPalette.quiet)
                Button("Refresh Profiles") { Task { await model.reloadProfiles() } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("refreshProfiles")
            }
            ForEach(model.profiles) { profile in
                Button {
                    Task { await model.chooseProfile(profile) }
                } label: {
                    HStack {
                        Image(systemName: "person.crop.circle.fill").font(.title2)
                        Text(profile.name)
                        Spacer()
                        if profile.hasPin { Image(systemName: "lock.fill").accessibilityHidden(true) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .focused($focusedProfile, equals: profile.id)
                .accessibilityLabel(Text(profile.name))
                .accessibilityHint(Text(model.error ?? ""))
                .accessibilityValue(profile.hasPin ? "PIN required" : "")
                .accessibilityIdentifier("profile-\(profile.id)")
                .disabled(model.isBusy)
            }
            Button("Sign Out", role: .destructive) { Task { await model.signOut() } }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("signOut")
                .disabled(model.isBusy)
        }
        .defaultFocus($focusedProfile, initialProfileID)
        .task(id: model.isBusy) {
            guard !model.isBusy else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            focusedProfile = initialProfileID
        }
    }
}

private struct ProfilePINForm: View {
    @ObservedObject var model: ViewerModel
    let profile: Profile
    let cancel: () -> Void
    @State private var pin = ""
    @FocusState private var focus: Field?
    private enum Field { case pin, unlock }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Unlock \(profile.name)").font(.largeTitle.bold())
            Text("Enter the 4–6 digit profile PIN.").foregroundStyle(ViewerPalette.quiet)
            SecureField("Profile PIN", text: $pin)
                .focused($focus, equals: .pin)
                .accessibilityIdentifier("profilePIN")
                .accessibilityHint(Text(model.error ?? ""))
                .onSubmit(unlock)
            VStack(alignment: .leading, spacing: 18) {
                Button("Unlock", action: unlock)
                    .buttonStyle(.borderedProminent)
                    .focused($focus, equals: .unlock)
                    .accessibilityIdentifier("unlockProfile")
                    .disabled(!Profile.isValidPIN(pin))
                Button("Go Back", action: cancel)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("cancelProfilePIN")
            }
        }
        .disabled(model.isBusy)
        .onExitCommand {
            if !model.isBusy { cancel() }
        }
        .defaultFocus($focus, .pin)
        // The picker and PIN form share a scroll view. Move focus once the
        // selected profile button has left the focus hierarchy.
        .task {
            await Task.yield()
            focus = .pin
        }
        #if targetEnvironment(simulator)
        .onAppear {
            if model.seedSyntheticForms {
                pin = ProcessInfo.processInfo.arguments.contains("-SyntheticWrongPIN") ? "0000" : "1234"
            }
        }
        #endif
    }

    private func unlock() {
        guard Profile.isValidPIN(pin) && !model.isBusy else { return }
        let submitted = pin
        pin = ""
        Task {
            await model.chooseProfile(profile, pin: submitted)
            if model.lockedProfile?.id == profile.id {
                await Task.yield()
                focus = .pin
            }
        }
    }
}
#endif
