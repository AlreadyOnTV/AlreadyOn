import AlreadyOnCore
import SwiftUI

// The PIN forms have their own focus order. The trust view never contains
// credential inputs so approval precedes any account authentication request.
struct OnboardingView: View {
    @ObservedObject var model: ViewerModel

    var body: some View {
        #if os(iOS)
        NavigationStack {
            PhoneOnboarding(model: model)
                .toolbar(.hidden, for: .navigationBar)
        }
        #else
        HStack(spacing: 80) {
            VStack(alignment: .leading, spacing: 32) {
                Image("AlreadyOnHeader")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 380)
                    .accessibilityLabel("AlreadyOn")
                    .accessibilityIdentifier("onboardingBrand")
                step("Server", icon: "server.rack", active: model.stage == .server || model.stage == .trust)
                step("Account", icon: "person.crop.circle", active: model.stage == .signIn)
                step("Profile", icon: "person.2", active: model.stage == .profiles)
                BuildStamp()
                if model.isBusy { ProgressView().accessibilityLabel("Contacting server") }
                if let message = model.error { ViewerBanner(message: message) }
            }
            .frame(width: 510, alignment: .leading)
            ScrollView {
                VStack(alignment: .leading) {
                    switch model.stage {
                    case .server: ServerForm(model: model)
                    case .trust: TrustForm(model: model)
                    case .signIn: SignInForm(model: model)
                    case .profiles:
                        if let profile = model.lockedProfile {
                            ProfilePINForm(model: model, profile: profile)
                                .id(profile.id)
                        } else {
                            ProfilePicker(model: model)
                        }
                    case .starting, .guide: EmptyView()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(48)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 820)
            .background(ViewerPalette.surface, in: RoundedRectangle(cornerRadius: 28))
        }
        .frame(maxWidth: 1600)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ViewerPalette.background.ignoresSafeArea())
        #endif
    }

    #if os(tvOS)
    private func step(_ title: String, icon: String, active: Bool) -> some View {
        Label(title, systemImage: icon)
            .font(.title3.bold())
            .foregroundStyle(active ? ViewerPalette.blue : ViewerPalette.quiet)
            .accessibilityAddTraits(active ? .isSelected : [])
    }
    #endif
}

#if os(tvOS)
private struct ServerForm: View {
    @ObservedObject var model: ViewerModel
    @FocusState private var focus: Field?
    private enum Field { case address, connect }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Connect to your server").font(.largeTitle.bold())
            Text("Enter the same HTTPS address you use to open AlreadyOn in a browser.")
                .foregroundStyle(ViewerPalette.quiet)
            TextField("Server address", text: $model.addressInput, prompt: Text("192.168.1.10:19900"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("serverAddress")
                .focused($focus, equals: .address)
                .onSubmit(connect)
            Button(action: connect) { Text("Continue") }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("connectServer")
                .focused($focus, equals: .connect)
                .disabled(!canConnect)
        }
        .defaultFocus($focus, canConnect ? .connect : .address)
        .onChange(of: model.isBusy) { _, busy in
            if !busy && model.error != nil { focus = .address }
        }
    }

    private var canConnect: Bool { !model.isBusy && !model.addressInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func connect() {
        guard canConnect else { return }
        Task { await model.connect() }
    }
}

private struct TrustForm: View {
    @ObservedObject var model: ViewerModel

    @FocusState private var backFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(model.isReplacingTrust ? "Server certificate changed" : "Verify your server")
                .font(.largeTitle.bold())
            Text(model.serverName).font(.title2)
            Text(model.addressInput).font(.callout.monospaced())
            Text("Compare this SHA-256 fingerprint with the one in your server’s TLS settings. Accept only if they match.")
                .foregroundStyle(ViewerPalette.quiet)
            if let trust = model.offeredTrust {
                Text(trust.fingerprint)
                    .font(.callout.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.primary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ViewerPalette.raised, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("SHA-256 fingerprint \(trust.fingerprint)")
            }
            VStack(alignment: .leading, spacing: 20) {
                Button("Go Back", action: model.returnToServer)
                    .focused($backFocused)
                    .buttonStyle(.bordered)
                Button("Accept Server Certificate") { Task { await model.acceptTrust() } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("acceptServerTrust")
            }
            .disabled(model.isBusy)
        }
        .defaultFocus($backFocused, true)
        .onExitCommand {
            if !model.isBusy { model.returnToServer() }
        }
    }
}

private struct SignInForm: View {
    @ObservedObject var model: ViewerModel
    @State private var username = ""
    @State private var pin = ""
    @FocusState private var focus: Field?
    private enum Field { case username, pin, signIn }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Sign in to \(model.serverName)").font(.largeTitle.bold())
            Text("Use your account username and the TV PIN set in the server’s web settings.")
                .foregroundStyle(ViewerPalette.quiet)
            TextField("Username", text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: .username)
                .accessibilityIdentifier("username")
                .onSubmit { focus = .pin }
            SecureField("TV PIN", text: $pin)
                .focused($focus, equals: .pin)
                .accessibilityIdentifier("tvPIN")
                .onSubmit(signIn)
            formActions {
                Button("Sign In", action: signIn)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("signIn")
                    .focused($focus, equals: .signIn)
                    .disabled(!canSignIn)
                Button("Change Server", action: model.returnToServer)
                    .accessibilityIdentifier("changeServer")
                    .buttonStyle(.bordered)
                    .disabled(model.isBusy)
            }
        }
        .defaultFocus($focus, .username)
        #if targetEnvironment(simulator)
        .onAppear {
            if model.synthetic {
                username = "viewer"
                pin = "123456"
            }
        }
        #endif
    }

    private var canSignIn: Bool {
        !model.isBusy && ServerClient.validTVLogin(username: username, pin: pin)
    }

    private func signIn() {
        guard canSignIn else { return }
        Task { await model.signIn(username: username, pin: pin) }
    }
}

private struct ProfilePicker: View {
    @ObservedObject var model: ViewerModel
    @FocusState private var focusedProfile: Int64?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Who’s watching?").font(.largeTitle.bold())
            if model.profiles.isEmpty && !model.isBusy {
                Text("No profiles are available for this account.").foregroundStyle(ViewerPalette.quiet)
                Button("Refresh Profiles") { Task { await model.reloadProfiles() } }
                    .buttonStyle(.borderedProminent)
            }
            ForEach(model.profiles) { profile in
                Button {
                    Task { await model.chooseProfile(profile) }
                } label: {
                    HStack {
                        Image(systemName: "person.crop.circle.fill").font(.title2)
                        Text(profile.name)
                        Spacer()
                        if profile.hasPin { Image(systemName: "lock.fill").accessibilityLabel("Locked") }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .focused($focusedProfile, equals: profile.id)
                .accessibilityIdentifier("profile-\(profile.id)")
                .disabled(model.isBusy)
            }
            Button("Sign Out", role: .destructive) { Task { await model.signOut() } }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("signOut")
                .disabled(model.isBusy)
        }
        .defaultFocus($focusedProfile, model.profiles.first?.id)
        .onChange(of: model.profiles.first?.id, initial: true) { _, id in
            if focusedProfile == nil && !model.isBusy { focusedProfile = id }
        }
        .onChange(of: model.isBusy) { _, busy in
            if focusedProfile == nil && !busy { focusedProfile = model.profiles.first?.id }
        }
    }
}

private var formActions: AnyLayout {
    // Down from the full-width PIN field should reach the primary action first.
    AnyLayout(VStackLayout(alignment: .leading, spacing: 18))
}

private struct ProfilePINForm: View {
    @ObservedObject var model: ViewerModel
    let profile: Profile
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
                .onSubmit(unlock)
            formActions {
                Button("Unlock", action: unlock)
                    .buttonStyle(.borderedProminent)
                    .focused($focus, equals: .unlock)
                    .accessibilityIdentifier("unlockProfile")
                    .disabled(!Profile.isValidPIN(pin) || model.isBusy)
                Button("Go Back", action: model.cancelProfilePIN)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("cancelProfilePIN")
                    .disabled(model.isBusy)
            }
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
            if model.synthetic {
                pin = ProcessInfo.processInfo.arguments.contains("-SyntheticWrongPIN") ? "0000" : "1234"
            }
        }
        #endif
    }

    private func unlock() {
        guard Profile.isValidPIN(pin) && !model.isBusy else { return }
        let submitted = pin
        Task {
            await model.chooseProfile(profile, pin: submitted)
            if model.lockedProfile?.id == profile.id {
                pin = ""
                focus = .pin
            }
        }
    }
}
#endif
