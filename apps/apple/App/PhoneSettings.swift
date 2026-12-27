#if os(iOS)
import AlreadyOnCore
import Foundation
import SwiftUI

// Quality belongs to the live player. Account and profile settings stay
// server-owned, so the sheet reflects each guide refresh without a local copy.
struct PhoneSettings: View {
    @ObservedObject var model: ViewerModel
    @ObservedObject var playback: PlaybackController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Server") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.serverName)
                            .font(.headline)
                            .accessibilityIdentifier("settingsServer")
                        Text(model.connectedOrigin)
                            .font(.callout.monospaced())
                            .foregroundStyle(ViewerPalette.quiet)
                            .accessibilityIdentifier("settingsOrigin")
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .contain)
                    Button {
                        dismiss()
                        Task { await model.reconnect() }
                    } label: {
                        Label("Reconnect", systemImage: "arrow.clockwise")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("settingsReconnect")
                }
                .listRowBackground(ViewerPalette.surface)

                if let profile = model.profile {
                    Section("Profile") {
                        Text(profile.name)
                            .font(.headline)
                            .accessibilityIdentifier("settingsProfile")
                        Button(role: .destructive) {
                            dismiss()
                            Task { await model.signOut() }
                        } label: {
                            Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                                .frame(minHeight: 44)
                        }
                        .accessibilityIdentifier("settingsSignOut")
                    }
                    .listRowBackground(ViewerPalette.surface)
                }

                Section {
                    ForEach(playback.qualityHeights, id: \.self) { height in
                        let selected = playback.maxHeight == height
                        Button {
                            playback.selectQuality(height)
                        } label: {
                            HStack {
                                Text(height == 0 ? "Auto" : "\(height)p")
                                    .foregroundStyle(.primary)
                                Spacer()
                                if selected {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(ViewerPalette.blue)
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settingsQuality-\(height)")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                } header: {
                    Text("Maximum quality")
                } footer: {
                    Text("Auto lets the server choose. A lower limit can help if playback stalls.")
                }
                .listRowBackground(ViewerPalette.surface)

                if let profile = model.profile {
                    Section {
                        LabeledContent("Guide clock", value: profile.clockDescription)
                        LabeledContent("Audio", value: profile.audioDescription)
                        LabeledContent("Subtitles", value: profile.subtitleDescription)
                    } header: {
                        Text("Profile preferences")
                    } footer: {
                        Text("Edit these preferences from Profile in the guide’s profile menu.")
                    }
                    .listRowBackground(ViewerPalette.surface)
                }
                Section("App") {
                    BuildStamp()
                }
                .listRowBackground(ViewerPalette.surface)
            }
            .disabled(model.isBusy)
            .scrollContentBackground(.hidden)
            .background(ViewerPalette.background)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settingsDone")
                }
            }
        }
    }
}
#endif
