#if os(tvOS)
import AlreadyOnCore
import SwiftUI

// Keep the server and current viewer visible while the remote scrolls the
// actions. Quality belongs to the same player used in the guide and fullscreen.
struct TVSettings: View {
    @ObservedObject var model: ViewerModel
    @ObservedObject var playback: PlaybackController
    @Environment(\.dismiss) private var dismiss
    @FocusState private var doneFocused: Bool

    var body: some View {
        HStack(spacing: 100) {
            VStack(alignment: .leading, spacing: 24) {
                BrandHeader()
                Text("Settings").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.serverName).font(.headline).accessibilityIdentifier("settingsServer")
                    Text(model.connectedOrigin)
                        .font(.callout.monospaced())
                        .foregroundStyle(ViewerPalette.quiet)
                        .accessibilityIdentifier("settingsOrigin")
                }
                if let profile = model.profile {
                    Text(profile.name).font(.title2.bold()).accessibilityIdentifier("settingsProfile")
                    VStack(alignment: .leading, spacing: 10) {
                        LabeledContent("Guide clock", value: profile.clockDescription)
                        LabeledContent("Audio", value: profile.audioDescription)
                        LabeledContent("Subtitles", value: profile.subtitleDescription)
                    }
                    .font(.callout)
                    Text("Edit profile preferences in AlreadyOn on the web.")
                        .font(.caption)
                        .foregroundStyle(ViewerPalette.quiet)
                }
                BuildStamp()
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Button(role: .destructive) {
                        dismiss()
                        Task { await model.signOut() }
                    } label: {
                        Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityIdentifier("settingsSignOut")
                    Button {
                        dismiss()
                        Task { await model.reconnect() }
                    } label: {
                        Label("Reconnect", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityIdentifier("settingsReconnect")
                    Button {
                        dismiss()
                    } label: {
                        Label("Done", systemImage: "checkmark.circle")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .focused($doneFocused)
                    .accessibilityIdentifier("settingsDone")
                    Text("Maximum quality")
                        .font(.headline)
                        .padding(.top, 16)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(playback.qualityMenuHeights, id: \.self) { height in
                        let selected = playback.maxHeight == height
                        Button { playback.selectQuality(height) } label: {
                            HStack {
                                Text(height == 0 ? "Auto" : "\(height)p")
                                Spacer()
                                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                            }
                        }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("settingsQuality-\(height)")
                    }
                    Text("Auto lets the server choose. Lower the limit if playback stalls.")
                        .font(.caption)
                        .foregroundStyle(ViewerPalette.quiet)
                }
                .padding(44)
                .buttonStyle(.bordered)
                .disabled(model.isBusy)
            }
            .frame(width: 690)
            .background(ViewerPalette.surface, in: RoundedRectangle(cornerRadius: 26))
        }
        .frame(maxWidth: 1600, maxHeight: 920)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ViewerPalette.background.ignoresSafeArea())
        .defaultFocus($doneFocused, true)
        .task {
            await Task.yield()
            doneFocused = true
        }
        .onExitCommand { dismiss() }
    }
}
#endif
