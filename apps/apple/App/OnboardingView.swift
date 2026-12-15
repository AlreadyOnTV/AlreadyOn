import AlreadyOnCore
import SwiftUI

// The PIN forms have their own focus order. The trust view never contains
// credential inputs so approval precedes any account authentication request.
struct OnboardingView: View {
    @ObservedObject var model: ViewerModel

    var body: some View {
        #if os(iOS)
        PhoneOnboarding(model: model)
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                BrandHeader()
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
                if let message = model.error { ViewerBanner(message: message) }
                if model.isBusy { ProgressView().accessibilityLabel("Contacting server") }
                BuildStamp()
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(Self.inset)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(ViewerPalette.background.ignoresSafeArea())
        #endif
    }

    private static var inset: CGFloat {
        #if os(tvOS)
        42
        #else
        24
        #endif
    }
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
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                #endif
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #if os(iOS)
                .keyboardType(.URL)
                #endif
                .accessibilityIdentifier("serverAddress")
                .focused($focus, equals: .address)
                .onSubmit(connect)
            Button(action: connect) { Text("Continue") }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("connectServer")
                .focused($focus, equals: .connect)
                .disabled(!canConnect)
        }
        #if os(tvOS)
        .defaultFocus($focus, model.synthetic ? .connect : .address)
        #endif
    }

    private var canConnect: Bool { !model.isBusy && !model.addressInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func connect() {
        guard canConnect else { return }
        #if os(iOS)
        focus = nil
        #endif
        Task { await model.connect() }
    }
}

private struct TrustForm: View {
    @ObservedObject var model: ViewerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(model.isReplacingTrust ? "Server certificate changed" : "Verify your server")
                .font(.largeTitle.bold())
            Text(model.serverName).font(.title2)
            Text("Compare this fingerprint with the certificate fingerprint in your AlreadyOn server’s TLS settings. Continue if they match.")
                .foregroundStyle(ViewerPalette.quiet)
            if let trust = model.offeredTrust {
                Text(trust.fingerprint)
                    .font(.callout.monospaced())
                    .foregroundStyle(.primary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ViewerPalette.surface, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("SHA-256 fingerprint \(trust.fingerprint)")
            }
            HStack {
                Button("Go Back", action: model.returnToServer)
                    .buttonStyle(.bordered)
                Button("Accept Server Certificate") { Task { await model.acceptTrust() } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("acceptServerTrust")
            }
            .disabled(model.isBusy)
        }
    }
}

#endif

struct SignInForm: View {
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
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                #endif
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: .username)
                .accessibilityIdentifier("username")
                .onSubmit { focus = .pin }
            SecureField("TV PIN", text: $pin)
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                #endif
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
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
        #if os(tvOS)
        .defaultFocus($focus, .username)
        #endif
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
        !model.isBusy && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (6...12).contains(pin.utf8.count) && pin.utf8.allSatisfy { (48...57).contains($0) }
    }

    private func signIn() {
        guard canSignIn else { return }
        #if os(iOS)
        focus = nil
        #endif
        Task { await model.signIn(username: username, pin: pin) }
    }
}

struct ProfilePicker: View {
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
        #if os(tvOS)
        .defaultFocus($focusedProfile, model.profiles.first?.id)
        .onChange(of: model.profiles.first?.id, initial: true) { _, id in
            if focusedProfile == nil && !model.isBusy { focusedProfile = id }
        }
        .onChange(of: model.isBusy) { _, busy in
            if focusedProfile == nil && !busy { focusedProfile = model.profiles.first?.id }
        }
        #endif
    }
}

private var formActions: AnyLayout {
    #if os(tvOS)
    // Down from the full-width PIN field should reach the primary action first.
    AnyLayout(VStackLayout(alignment: .leading, spacing: 18))
    #else
    AnyLayout(HStackLayout())
    #endif
}

struct ProfilePINForm: View {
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
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                #endif
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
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
        #if os(tvOS)
        .defaultFocus($focus, .pin)
        // The picker and PIN form share a scroll view. Move focus once the
        // selected profile button has left the focus hierarchy.
        .task {
            await Task.yield()
            focus = .pin
        }
        #endif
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
        #if os(iOS)
        focus = nil
        #endif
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
