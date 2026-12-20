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
                    case .signIn: TVSignIn(model: model)
                    case .profiles: TVProfiles(model: model)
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
        // The enclosing scroll view can focus the first field before
        // the saved address is available to its default focus pass.
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            focus = canConnect ? .connect : .address
        }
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
#endif
