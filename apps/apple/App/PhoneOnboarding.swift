#if os(iOS)
import AlreadyOnCore
import SwiftUI

// The phone uses a single scroll surface so the keyboard, large type and
// landscape layouts can all keep the active form within reach.
struct PhoneOnboarding: View {
    @ObservedObject var model: ViewerModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Image("AlreadyOnHeader")
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 182)
                    .accessibilityLabel("AlreadyOn")
                    .accessibilityIdentifier("onboardingBrand")
                HStack(spacing: 6) {
                    ForEach(1...3, id: \.self) { position in
                        Capsule().fill(position <= step ? ViewerPalette.blue : ViewerPalette.raised)
                            .frame(height: 4)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Step \(step) of 3")
                if let message = model.error { ViewerBanner(message: message) }
                switch model.stage {
                case .server: PhoneServer(model: model)
                case .trust: PhoneTrust(model: model)
                case .signIn: PhoneSignIn(model: model)
                case .profiles: PhoneProfiles(model: model)
                case .starting, .guide: EmptyView()
                }
                if model.isBusy { ProgressView("Contacting server") }
                BuildStamp()
            }
            .frame(maxWidth: 480, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background {
            LinearGradient(colors: [ViewerPalette.blue.opacity(0.14), .clear],
                           startPoint: .topLeading, endPoint: .center)
                .background(ViewerPalette.background)
                .ignoresSafeArea()
        }
    }

    private var step: Int {
        switch model.stage {
        case .signIn: 2
        case .profiles: 3
        default: 1
        }
    }
}

extension View {
    func phoneField() -> some View {
        self.padding(.horizontal, 14)
            .frame(minHeight: 52)
            .background(ViewerPalette.surface, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(ViewerPalette.quiet.opacity(0.45)))
    }
}

struct PhonePrimaryStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 52)
            .foregroundStyle(enabled ? ViewerPalette.background : ViewerPalette.quiet)
            .background(enabled ? ViewerPalette.blue : ViewerPalette.raised,
                        in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}

private struct PhoneServer: View {
    @ObservedObject var model: ViewerModel
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect to your server")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            Text("Enter the hostname or IP address you use to open AlreadyOn. Include the port if needed.")
                .foregroundStyle(ViewerPalette.quiet)
            VStack(alignment: .leading, spacing: 8) {
                Text("Server address").font(.subheadline.bold())
                HStack(spacing: 8) {
                    TextField("Server address", text: $model.addressInput, prompt: Text("media.local:19900"))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($editing)
                        .submitLabel(.go)
                        .onSubmit(connect)
                        .accessibilityIdentifier("serverAddress")
                    if !model.addressInput.isEmpty {
                        Button {
                            model.addressInput = ""
                            editing = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Clear address")
                        .accessibilityIdentifier("clearServerAddress")
                    }
                }
                .phoneField()
            }
            Button("Continue", action: connect)
                .buttonStyle(PhonePrimaryStyle())
                .disabled(!canConnect)
                .accessibilityIdentifier("connectServer")
            Label("Connections use HTTPS. Allow local network access when prompted.", systemImage: "lock")
                .font(.footnote)
                .foregroundStyle(ViewerPalette.quiet)
        }
        .disabled(model.isBusy)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { editing = false }.accessibilityIdentifier("dismissKeyboard")
            }
        }
    }

    private var canConnect: Bool {
        !model.isBusy && !model.addressInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func connect() {
        guard canConnect else { return }
        editing = false
        Task { await model.connect() }
    }
}

private struct PhoneTrust: View {
    @ObservedObject var model: ViewerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.isReplacingTrust ? "Server certificate changed" : "Verify your server")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            Text(model.serverName).font(.title2.bold())
            Text(model.addressInput).font(.callout.monospaced())
            Text("Compare this SHA-256 fingerprint with the one in the server’s TLS settings. Accept only if they match.")
                .foregroundStyle(ViewerPalette.quiet)
            if let trust = model.offeredTrust {
                Text(trust.fingerprint)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(14)
                    .background(ViewerPalette.surface, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityIdentifier("serverFingerprint")
                if model.isReplacingTrust {
                    Text("Replacing this certificate signs you out on this device.").font(.callout)
                }
                Button("Accept Server Certificate") { Task { await model.acceptTrust() } }
                    .buttonStyle(PhonePrimaryStyle())
                    .accessibilityIdentifier("acceptServerTrust")
            }
            Button("Go Back", action: model.returnToServer)
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("changeServer")
        }
        .disabled(model.isBusy)
    }
}

// The credentials live only in this stage. Server navigation removes
// the form, and a failed attempt leaves the username ready for correction.
private struct PhoneSignIn: View {
    @ObservedObject var model: ViewerModel
    @State private var username = ""
    @State private var pin = ""
    @FocusState private var focus: Field?
    private enum Field { case username, pin }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Sign in to \(model.serverName)")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            Text("Use your account username and its 6–12 digit TV pairing PIN from AlreadyOn web settings.")
                .foregroundStyle(ViewerPalette.quiet)
            TextField("Username", text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.next)
                .focused($focus, equals: .username)
                .onSubmit { focus = .pin }
                .phoneField()
                .accessibilityIdentifier("username")
            SecureField("TV pairing PIN", text: $pin)
                .keyboardType(.numberPad)
                .submitLabel(.done)
                .focused($focus, equals: .pin)
                // Completing the keyboard only dismisses it. The viewer chooses when to sign in.
                .onSubmit { focus = nil }
                .onChange(of: pin) { _, value in
                    let normalized = ServerClient.normalizedTVPIN(value)
                    if normalized != value { pin = normalized }
                }
                .phoneField()
                .accessibilityIdentifier("tvPIN")
            Button("Sign In", action: signIn)
                .buttonStyle(PhonePrimaryStyle())
                .disabled(!canSignIn)
                .accessibilityIdentifier("signIn")
            Button(action: model.returnToServer) {
                Label("Change Server", systemImage: "server.rack")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .accessibilityIdentifier("changeServer")
        }
        .disabled(model.isBusy)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focus = nil }.accessibilityIdentifier("dismissKeyboard")
            }
        }
        #if targetEnvironment(simulator)
        .onAppear {
            if model.seedSyntheticForms {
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
        focus = nil
        let account = username
        let submitted = pin
        pin = ""
        Task { await model.signIn(username: account, pin: submitted) }
    }
}
#endif
