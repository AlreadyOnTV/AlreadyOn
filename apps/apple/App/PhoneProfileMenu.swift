#if os(iOS)
import AlreadyOnCore
import SwiftUI
import UIKit

// Browsing the menu leaves the guide and its player mounted. Only choosing
// Switch Profile enters the existing profile-selection flow.
struct PhoneProfileMenu: View {
    @ObservedObject var model: ViewerModel
    let onSettings: () -> Void
    var onPresentationChange: (Bool) -> Void = { _ in }
    @State private var menuOpen = false
    @State private var editorOpen = false
    @State private var pendingAction: Action?

    private enum Action { case switchProfile, editProfile, settings, signOut }

    var body: some View {
        Button { menuOpen = true } label: {
            HStack(spacing: 8) {
                PhoneProfileAvatar(model: model, name: model.profile?.name ?? "", icon: model.profile?.icon)
                Text(model.profile?.name ?? "Profiles")
                    .font(.headline.bold())
                    .lineLimit(1)
                    .foregroundStyle(ViewerPalette.blue)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isBusy)
        .accessibilityLabel("Profile menu")
        .accessibilityValue(Text(model.profile?.name ?? ""))
        .accessibilityIdentifier("profileMenu")
        .popover(isPresented: $menuOpen, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 0) {
                menuItem("Switch Profile", id: "changeProfile", action: .switchProfile)
                menuItem("Profile", id: "profilePreferences", action: .editProfile)
                if model.profile?.role == "admin" {
                    menuItem("Settings", id: "viewerSettings", action: .settings)
                }
                menuItem("Sign Out", id: "profileMenuSignOut", action: .signOut)
            }
            .padding(.vertical, 4)
            .frame(minWidth: 168)
            .background(ViewerPalette.surface)
            .presentationCompactAdaptation(.popover)
            .onDisappear(perform: performPendingAction)
        }
        .sheet(isPresented: $editorOpen) {
            if let profile = model.profile {
                PhoneProfileEditor(model: model, profile: profile)
                    .id(profile.id)
            }
        }
        .onChange(of: menuOpen || editorOpen || pendingAction != nil) { _, isPresented in
            onPresentationChange(isPresented)
        }
    }

    private func menuItem(_ title: String, id: String, action: Action) -> some View {
        Button {
            pendingAction = action
            menuOpen = false
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func performPendingAction() {
        guard let action = pendingAction else { return }
        pendingAction = nil
        switch action {
        case .switchProfile: Task { await model.changeProfile() }
        case .editProfile: editorOpen = true
        case .settings: onSettings()
        case .signOut: Task { await model.signOut() }
        }
    }
}

struct PhoneAvatarPreset: Identifiable {
    let id: String
    let emoji: String
    let rgb: UInt32

    var color: Color {
        Color(red: Double((rgb >> 16) & 255) / 255,
              green: Double((rgb >> 8) & 255) / 255,
              blue: Double(rgb & 255) / 255)
    }

    // Keep preset IDs and artwork aligned with Android and the WebUI.
    static let all = [
        Self(id: "fox", emoji: "🦊", rgb: 0xe07a3e), Self(id: "cat", emoji: "🐱", rgb: 0xe07ab0),
        Self(id: "dog", emoji: "🐶", rgb: 0xd9a441), Self(id: "lion", emoji: "🦁", rgb: 0xe0b93e),
        Self(id: "panda", emoji: "🐼", rgb: 0x7a8a99), Self(id: "koala", emoji: "🐨", rgb: 0x8f8f8f),
        Self(id: "owl", emoji: "🦉", rgb: 0x8a6a4a), Self(id: "frog", emoji: "🐸", rgb: 0x5fa35f),
        Self(id: "monkey", emoji: "🐵", rgb: 0xb08a5a), Self(id: "rabbit", emoji: "🐰", rgb: 0xa08ad0)
    ]
}

struct PhoneProfileAvatar: View {
    let model: ViewerModel
    let name: String
    let icon: String?
    var size: CGFloat = 32
    @State private var uploaded: UIImage?

    var body: some View {
        let preset = PhoneAvatarPreset.all.first { $0.id == icon }
        ZStack {
            (preset?.color ?? ViewerPalette.raised)
            if let uploaded {
                Image(uiImage: uploaded).resizable().scaledToFill()
            } else {
                Text(preset?.emoji ?? name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { $0.uppercased() } ?? "?")
                    .font(.system(size: size * 0.56, weight: .bold))
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
        .task(id: icon) {
            uploaded = nil
            guard let icon, icon.hasPrefix("/profile-icons/"),
                  let data = try? await model.profileIconData(icon), !Task.isCancelled else { return }
            uploaded = UIImage(data: data)
        }
    }
}
#endif
