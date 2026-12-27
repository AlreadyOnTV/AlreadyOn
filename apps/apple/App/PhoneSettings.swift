#if os(iOS)
import AlreadyOnCore
import Foundation
import SwiftUI

struct PhoneSettings: View {
    @ObservedObject var model: ViewerModel
    @ObservedObject var playback: PlaybackController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var section = Section.updates
    @State private var showsConnection = false

    private enum Section: String, CaseIterable {
        case updates = "Updates"
        case profiles = "Profiles"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            heading
            tabs
            switch section {
            case .updates: updates
            case .profiles: PhoneManagedProfiles(model: model)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 12)
        .frame(maxWidth: 740)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(ViewerPalette.background.ignoresSafeArea())
        .onChange(of: model.profile?.role, initial: true) { _, role in
            if role != "admin" { dismiss() }
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                branding
                Spacer(minLength: 0)
                profileMenu
            }
            VStack(alignment: .leading, spacing: 6) {
                branding
                profileMenu
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ViewerPalette.surface, in: RoundedRectangle(cornerRadius: 12))
    }

    private var branding: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image("AlreadyOnHeader")
                .resizable()
                .scaledToFit()
                .frame(idealWidth: 194, maxWidth: 194)
            Text("Your library, tuned to you")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ViewerPalette.quiet)
                .padding(.leading, 34)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("AlreadyOn")
    }

    private var profileMenu: some View {
        PhoneProfileMenu(model: model, onSettings: { section = .updates })
    }

    private var heading: some View {
        HStack(spacing: 8) {
            Text("Settings")
                .font(.title2)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button { dismiss() } label: {
                Label("Back to Guide", systemImage: "arrow.left")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(ViewerPalette.blue)
            .accessibilityIdentifier("settingsDone")
        }
    }

    private var tabs: some View {
        HStack(spacing: 0) {
            ForEach(Section.allCases, id: \.self) { tab in
                Button { section = tab } label: {
                    Text(tab.rawValue)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ViewerPalette.blue)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .overlay(alignment: .bottom) {
                            if section == tab {
                                Capsule().fill(ViewerPalette.blue).frame(width: 48, height: 3)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(section == tab ? .isSelected : [])
                .accessibilityIdentifier("settings\(tab.rawValue)")
            }
        }
        .background(alignment: .bottom) {
            Rectangle().fill(ViewerPalette.raised).frame(height: 1)
        }
        .background(ViewerPalette.surface)
    }

    private var updates: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("TestFlight Updates")
                    .font(.title2)
                    .accessibilityAddTraits(.isHeader)
                BuildStamp()
                Button(action: launchTestFlight) {
                    Label("Open TestFlight", systemImage: "arrow.up.right")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("settingsOpenTestFlight")
                connectionDisclosure
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 16)
        }
    }

    private var connectionDisclosure: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { showsConnection.toggle() } label: {
                HStack(spacing: 8) {
                    Text("Connection and Playback")
                    Spacer(minLength: 0)
                    Image(systemName: showsConnection ? "chevron.down" : "chevron.right")
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.subheadline.weight(.semibold))
            .accessibilityValue(showsConnection ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("settingsConnection")
            if showsConnection { connectionSettings }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(ViewerPalette.surface, in: RoundedRectangle(cornerRadius: 12))
    }

    private var connectionSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.serverName)
                .font(.headline)
                .accessibilityIdentifier("settingsServer")
            Text(model.connectedOrigin)
                .font(.callout.monospaced())
                .foregroundStyle(ViewerPalette.quiet)
                .accessibilityIdentifier("settingsOrigin")
            if let profile = model.profile {
                Text(profile.name)
                    .accessibilityIdentifier("settingsProfile")
            }
            Button {
                dismiss()
                Task { await model.reconnect() }
            } label: {
                Label("Reconnect", systemImage: "arrow.clockwise")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("settingsReconnect")

            Text("Maximum quality")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ViewerPalette.quiet)
            ForEach(playback.qualityMenuHeights, id: \.self) { height in
                let selected = playback.maxHeight == height
                Button {
                    playback.selectQuality(height)
                } label: {
                    HStack {
                        Text(height == 0 ? "Auto" : "\(height)p")
                        Spacer(minLength: 0)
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
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("settingsQuality-\(height)")
            }
            Button(role: .destructive) {
                dismiss()
                Task { await model.signOut() }
            } label: {
                Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("settingsSignOut")
        }
        .disabled(model.isBusy)
    }

    private func launchTestFlight() {
        let store = URL(string: "https://apps.apple.com/app/testflight/id899247664")
        guard let app = URL(string: "itms-beta://") else {
            if let store { openURL(store) }
            return
        }
        // No invitation token is needed to open the tester's existing TestFlight app.
        openURL(app) { accepted in
            if !accepted, let store { openURL(store) }
        }
    }
}
#endif
