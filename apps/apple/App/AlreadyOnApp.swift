import AlreadyOnCore
import SwiftUI

// Startup keeps the guide and the onboarding views out of the navigation stack
// until the Keychain session has been checked against the selected server.
@main
@MainActor
struct AlreadyOnApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = ViewerModel()
    #if os(iOS)
    @StateObject private var pictureInPicture = PhonePictureInPicture()
    #endif

    var body: some Scene {
        WindowGroup {
            ZStack {
                switch model.stage {
                case .guide:
                    GuideView(model: model, playback: model.playback)
                case .starting:
                    VStack(spacing: 24) {
                        BrandHeader()
                        ProgressView("Connecting to server")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ViewerPalette.background)
                case .server, .trust, .signIn, .profiles:
                    OnboardingView(model: model)
                }
            }
            .preferredColorScheme(.dark)
            .tint(ViewerPalette.blue)
            .task {
                #if os(iOS)
                pictureInPicture.changed = { [weak model] active, stoppedAfterStarting in
                    model?.pictureInPictureChanged(active, stoppedAfterStarting: stoppedAfterStarting)
                }
                // The guide and the fullscreen cover remain in their original
                // presentation while AVKit owns the floating video.
                pictureInPicture.restore = { [weak model] in
                    guard let model, model.stage == .guide, model.selectedChannel != nil else { return false }
                    if model.showPlayer { PlayerView.requestOrientation(.landscape) }
                    return true
                }
                #endif
                await model.start()
            }
            .onChange(of: scenePhase) { _, phase in
                #if os(iOS)
                pictureInPicture.scenePhaseChanged(phase)
                #endif
                model.scenePhaseChanged(phase)
            }
            #if os(iOS)
            .environmentObject(pictureInPicture)
            .onChange(of: model.stage) { _, stage in
                if stage != .guide { pictureInPicture.stop() }
            }
            .onChange(of: model.selectedChannelID) { _, channel in
                if channel == nil { pictureInPicture.stop() }
            }
            .alert("Picture in Picture couldn’t start", isPresented: $pictureInPicture.startFailed) {
                Button("OK", role: .cancel) {}
            }
            #endif
        }
    }
}

enum ViewerPalette {
    static let background = Color(red: 0.046, green: 0.055, blue: 0.075)
    static let surface = Color(red: 0.088, green: 0.108, blue: 0.145)
    static let raised = Color(red: 0.137, green: 0.161, blue: 0.209)
    static let blue = Color(red: 0.27, green: 0.56, blue: 1)
    static let quiet = Color(red: 0.65, green: 0.70, blue: 0.78)
}

struct BrandHeader: View {
    var body: some View {
        HStack(spacing: 10) {
            Image("AlreadyOnHeader")
                .resizable()
                .scaledToFit()
                .frame(width: Self.brandWidth)
        }
        .accessibilityLabel("AlreadyOn")
    }

    private static var brandWidth: CGFloat {
        #if os(tvOS)
        250
        #else
        138
        #endif
    }
}

struct ViewerBanner: View {
    let message: String
    #if os(iOS)
    @AccessibilityFocusState private var readingError: Bool
    #endif

    var body: some View {
        Label(message, systemImage: "exclamationmark.circle.fill")
            .font(.callout)
            .foregroundStyle(Color(red: 1, green: 0.72, blue: 0.68))
            .padding(.vertical, 10)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.red.opacity(0.13), in: RoundedRectangle(cornerRadius: 12))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(message))
            .accessibilityIdentifier("viewerError")
            #if os(iOS)
            .accessibilityFocused($readingError)
            .onAppear { readingError = true }
            #endif
    }
}

struct BuildStamp: View {
    private var version: String { info("CFBundleShortVersionString") ?? "1.0" }
    private var build: String { info("CFBundleVersion") ?? "1" }
    private var source: String { info("AlreadyOnSource") ?? "development" }
    private var revision: String { info("AlreadyOnRevision") ?? "unknown" }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Version \(version) · Build \(build)").accessibilityIdentifier("appBuild")
            Text("\(source) · \(String(revision.prefix(12)))").accessibilityIdentifier("appSource")
        }
        .font(.caption2)
        .foregroundStyle(ViewerPalette.quiet)
        .accessibilityElement(children: .contain)
    }

    private func info(_ key: String) -> String? {
        Bundle.main.object(forInfoDictionaryKey: key) as? String
    }
}
