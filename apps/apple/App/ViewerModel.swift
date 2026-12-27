import AlreadyOnCore
import AVFoundation
import Foundation
import SwiftUI

// One viewer session owns both the guide preview and the fullscreen player.
@MainActor
final class ViewerModel: ObservableObject {
    enum ResumeState { case ready, checking, offline }
    @Published private(set) var resumeState = ResumeState.ready

    enum Stage { case starting, server, trust, signIn, profiles, guide }

    @Published private(set) var stage = Stage.starting
    @Published private(set) var isBusy = false
    @Published private(set) var serverName = ""
    @Published private(set) var offeredTrust: ServerTrust?
    @Published private(set) var isReplacingTrust = false
    @Published private(set) var profiles = [Profile]()
    @Published private(set) var lockedProfile: Profile?
    @Published private(set) var profile: Profile?
    private(set) var scheduleRevision = 0
    @Published private(set) var channels = [GuideChannel]() {
        didSet { scheduleRevision += 1 }
    }
    @Published private(set) var selectedChannelID: Int64?
    @Published private(set) var error: String?
    @Published private(set) var isPaused = false
    @Published private(set) var isMuted = false
    @Published private(set) var isPictureInPictureActive = false
    @Published var addressInput = ""
    @Published var showPlayer = false

    let playback: PlaybackController
    let synthetic: Bool
    private let defaults: UserDefaults
    private var client: ServerClient?
    private var candidate: ServerClient?
    private var guideGeneration = 0
    private var guideRefresh: Task<Void, Never>?
    #if os(iOS)
    private var isSavingManagedProfile = false
    #endif
    #if targetEnvironment(simulator)
    private var fixtureServer: RememberedServer?

    // Manual UI journeys exercise the same blank forms as an installed app.
    var seedSyntheticForms: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        return synthetic && !arguments.contains("-SyntheticManualEntry") &&
            !arguments.contains("-SyntheticManualCredentials")
    }
    #endif
    private var started = false
    private var isBackgrounded = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        #if targetEnvironment(simulator)
        if let address = ServerClient.syntheticAddress {
            synthetic = true
            playback = PlaybackController()
            if !ProcessInfo.processInfo.arguments.contains("-SyntheticManualEntry") { addressInput = address.host }
            return
        }
        #endif
        synthetic = false
        playback = PlaybackController(defaults: defaults)
        addressInput = defaults.string(forKey: Key.recentServer) ?? ""
    }

    var connectedOrigin: String { client?.origin.absoluteString ?? "" }

    // Reuse the full connection path, including Keychain validation,
    // changed certificate approval and the locked-profile picker.
    func reconnect() async {
        guard stage == .guide, !isBusy, let origin = client?.origin else { return }
        returnToServer()
        addressInput = origin.absoluteString
        stage = .starting
        await connect()
    }

    var selectedChannel: GuideChannel? { channels.first { $0.id == selectedChannelID } }

    func start() async {
        guard !started else { return }
        started = true
        playback.onCertificateFailure = { [weak self] source in
            guard let self, self.client === source, self.stage == .guide else { return }
            self.requireReconnect()
        }
        playback.onSessionExpired = { [weak self] source in
            guard let self, self.client === source, self.stage == .guide else { return }
            self.sessionExpired()
        }
        #if targetEnvironment(simulator)
        if synthetic && ProcessInfo.processInfo.arguments.contains("-SyntheticSavedSession") {
            do {
                try await ServerClient.seedSyntheticSession()
                let locked = ProcessInfo.processInfo.arguments.contains("-SyntheticLockedSession")
                fixtureServer = RememberedServer(name: "Household", lastProfile: locked ? 2 : 1)
                await connect()
                return
            } catch {
                self.error = Self.message(for: error)
            }
        }
        #endif
        if synthetic || addressInput.isEmpty {
            stage = .server
        } else {
            await connect()
        }
    }

    func connect() async {
        await perform {
            let address = try ServerAddress(addressInput)
            #if targetEnvironment(simulator)
            if let fixture = ServerClient.syntheticAddress, address != fixture {
                throw ServerConnectionError.invalidAddress
            }
            #endif
            let saved = savedServer(for: address)
            let approved = try ServerTrust.saved(certificatePEM: saved?.certificate, fingerprint: saved?.fingerprint)
            let api = ServerClient(address: address, trust: approved)
            do {
                if try await restore(api, saved: saved) { return }
                let info = try await api.pairingServer()
                try prepareSignIn(api, name: info.name, enabled: info.pairingEnabled, saved: saved)
            } catch where ServerConnectionError.isCertificateFailure(error) {
                let trust = try await ServerClient.offerTrust(at: address)
                guard approved?.fingerprint != trust.fingerprint else { throw ServerConnectionError.invalidCertificate }
                let pinned = ServerClient(address: address, trust: trust)
                let info = try await pinned.pairingServer()
                guard info.pairingEnabled else { throw ServerConnectionError.pairingUnavailable }
                candidate = pinned
                serverName = info.name
                offeredTrust = trust
                isReplacingTrust = approved != nil
                stage = .trust
            }
        }
        if stage == .starting { stage = .server }
    }

    func acceptTrust() async {
        await perform {
            guard let candidate, let offeredTrust else { return }
            try await candidate.clearSession()
            let saved = RememberedServer(name: serverName, certificate: offeredTrust.certificatePEM, fingerprint: offeredTrust.fingerprint)
            try prepareSignIn(candidate, name: serverName, enabled: true, saved: saved)
            self.candidate = nil
            self.offeredTrust = nil
        }
    }

    func signIn(username: String, pin: String) async {
        await perform {
            guard let client else { return }
            let status = try await client.signIn(username: username.trimmingCharacters(in: .whitespacesAndNewlines), pin: pin)
            try await openProfiles(client, status: status)
        }
    }

    func chooseProfile(_ selected: Profile, pin: String? = nil) async {
        error = nil
        await perform {
            guard let client else { return }
            let available = try await client.profiles()
            profiles = available
            guard let current = available.first(where: { $0.id == selected.id }) else {
                lockedProfile = nil
                throw ViewerError.profileUnavailable
            }
            if current.hasPin {
                guard let pin else {
                    lockedProfile = current
                    return
                }
                guard Profile.isValidPIN(pin), try await client.unlock(current, pin: pin) else { throw ViewerError.invalidPIN }
            }
            try await showGuide(client, profile: current)
        }
    }

    func cancelProfilePIN() {
        lockedProfile = nil
        error = nil
    }

    func watch(_ row: GuideChannel, fullscreen: Bool = true) {
        // A tap or remote press can land after a refresh or an airing end.
        guard resumeState == .ready, let profile, let client, let channel = channels.first(where: { $0.id == row.id }),
              channel.currentAiring(at: Date()) != nil else { return }
        if selectedChannelID != channel.id || (playback.state == .idle && !isPaused) {
            selectedChannelID = channel.id
            isPaused = false
            playback.tune(channel: channel, profile: profile, client: client)
            if isBackgrounded && !isPictureInPictureActive {
                playback.suspend()
                resumeState = .checking
            }
        }
        if fullscreen { showPlayer = true }
        applyMute()
    }

    func playerDidClose() { applyMute() }

    func togglePause() {
        guard resumeState == .ready, selectedChannelID != nil, isPaused || playback.state == .playing else { return }
        isPaused.toggle()
        if isPaused { playback.suspend() }
        else { playback.retry() }
    }

    func toggleMute() {
        isMuted.toggle()
        applyMute()
    }

    private func applyMute() {
        playback.player.isMuted = isMuted
    }

    func pictureInPictureChanged(_ active: Bool, stoppedAfterStarting: Bool) {
        guard stage == .guide, active != isPictureInPictureActive else { return }
        isPictureInPictureActive = active
        playback.pictureInPictureActive = active
        if !active {
            // System PiP can pause AVPlayer without pressing the in-app button.
            if stoppedAfterStarting && playback.state == .playing && playback.player.timeControlStatus == .paused {
                isPaused = true
                playback.suspend()
            }
            if isBackgrounded {
                playback.suspend()
                resumeState = .checking
            }
        }
        applyMute()
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            isBackgrounded = true
            guard stage == .guide else { return }
            // A request started before suspension cannot authorize a new tune.
            invalidateRefresh()
            guard !isPictureInPictureActive else { return }
            playback.suspend()
            resumeState = .checking
        case .active:
            guard isBackgrounded else { return }
            isBackgrounded = false
            guard stage == .guide else { return }
            Task { await refreshGuide() }
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    func stepChannel(_ offset: Int, fullscreen: Bool = true) {
        if let next = channels.playableChannel(from: selectedChannelID, step: offset, at: Date()) {
            watch(next, fullscreen: fullscreen)
        }
    }

    func refreshGuide() async {
        guard stage == .guide, !isBackgrounded else { return }
        // A pull, timer tick and foreground transition can coincide. Share
        // one request so an older response cannot replace the new lineup.
        if let guideRefresh {
            await guideRefresh.value
            return
        }
        let generation = guideGeneration
        let refresh = Task { await loadLatestGuide() }
        guideRefresh = refresh
        await refresh.value
        if generation == guideGeneration { guideRefresh = nil }
    }

    private func loadLatestGuide() async {
        guard !Task.isCancelled, let client, let profile, stage == .guide, !isBackgrounded else { return }
        // Returning to the same profile after a new login can reuse both the
        // client and the profile ID. Ignore replies from the previous guide.
        let generation = guideGeneration
        func current() -> Bool {
            !Task.isCancelled && !isBackgrounded && stage == .guide && generation == guideGeneration && self.client === client
        }
        let resuming = resumeState != .ready
        do {
            if resuming {
                resumeState = .checking
                let status = try await client.authStatus()
                guard current() else { return }
                guard status.authenticated else {
                    sessionExpired()
                    return
                }
                if status.mustChangePassword == true {
                    await signOut()
                    error = ViewerError.passwordChangeRequired.localizedDescription
                    return
                }
            }
            let available = try await client.profiles()
            guard current() else { return }
            profiles = available
            // Do not leave an old lineup playing while a restricted replacement loads.
            guard let updated = available.first(where: { $0.id == profile.id }),
                  profile.canContinueViewing(as: updated) else {
                leaveGuide()
                forgetProfile()
                stage = .profiles
                error = "This profile changed or is no longer available. Choose a profile to continue."
                return
            }
            let latest = try await client.guide(for: updated)
            guard current() else { return }
            self.profile = updated
            channels = latest
            resumeState = .ready
            if let selectedChannelID,
               latest.first(where: { $0.id == selectedChannelID })?.currentAiring(at: Date()) == nil {
                playback.stop()
                isPaused = false
                self.selectedChannelID = nil
                showPlayer = false
            } else {
                playback.updatePreferences(updated)
                if resuming, selectedChannelID != nil, !isPaused, playback.state == .idle {
                    playback.retry()
                }
            }
        } catch let error as ServerError where error.isSessionExpired {
            guard current() else { return }
            sessionExpired()
        } catch where ServerConnectionError.isCertificateFailure(error) {
            guard current(), !isBusy else { return }
            requireReconnect()
        } catch {
            // A routine refresh can retain a playing stream. On return
            // keep the player suspended until the fresh checks succeed.
            if current() && resuming { resumeState = .offline }
        }
    }

    private func invalidateRefresh() {
        guideGeneration += 1
        guideRefresh?.cancel()
        guideRefresh = nil
    }

    private func leaveGuide() {
        invalidateRefresh()
        resumeState = .ready
        isPictureInPictureActive = false
        playback.pictureInPictureActive = false
        playback.stop()
        showPlayer = false
        isPaused = false
        profile = nil
        lockedProfile = nil
        channels = []
        selectedChannelID = nil
    }

    func changeProfile() async {
        guard !isBusy, stage == .guide else { return }
        leaveGuide()
        forgetProfile()
        error = nil
        stage = .profiles
        await reloadProfiles()
    }

    func reloadProfiles() async {
        await perform {
            if let client { profiles = try await client.profiles() }
        }
    }

    #if os(iOS)
    func loadManagedProfiles() async throws {
        _ = try await managedProfilesContext()
    }

    func applyManagedProfileAction(_ action: ManagedProfileAction) async throws {
        guard !isSavingManagedProfile else { throw CancellationError() }
        isSavingManagedProfile = true
        defer { isSavingManagedProfile = false }

        let (client, selected, generation) = try await managedProfilesContext()
        if let id = action.profileID, !profiles.contains(where: { $0.id == id }) {
            throw ViewerError.profileUnavailable
        }
        let updated = try await client.applyManagedProfileAction(action)
        guard isCurrentManagedProfileContext(client, selected, generation) else { throw CancellationError() }

        // A refresh may still have the profile list from before the write. Use
        // the server's write response so a failed follow-up read cannot hide it.
        invalidateRefresh()
        var available = profiles.filter { $0.id != (updated?.id ?? action.profileID) }
        if let updated { available.append(updated) }
        applyManagedProfiles(available.sorted { $0.id < $1.id }, selected: selected)
    }

    private func managedProfilesContext() async throws -> (ServerClient, Profile, Int) {
        guard stage == .guide, !isBusy, let client, let selected = profile, selected.role == "admin" else {
            throw ViewerError.profileManagementUnavailable
        }
        let generation = guideGeneration
        let available = try await client.profiles()
        guard isCurrentManagedProfileContext(client, selected, generation), !Task.isCancelled else {
            throw CancellationError()
        }
        applyManagedProfiles(available, selected: selected)
        guard let profile, profile.role == "admin" else { throw ViewerError.profileManagementUnavailable }
        return (client, profile, generation)
    }

    private func isCurrentManagedProfileContext(_ client: ServerClient, _ selected: Profile, _ generation: Int) -> Bool {
        stage == .guide && self.client === client && guideGeneration == generation && profile?.id == selected.id
    }

    private func applyManagedProfiles(_ available: [Profile], selected: Profile) {
        profiles = available
        guard let updated = available.first(where: { $0.id == selected.id }), selected.canContinueViewing(as: updated) else {
            // A removed profile or changed access rules invalidate its playing guide.
            leaveGuide()
            forgetProfile()
            stage = .profiles
            return
        }
        profile = updated
        playback.updatePreferences(updated)
    }
    #endif

    func profileIconData(_ path: String) async throws -> Data {
        guard let client else { throw ViewerError.profileUnavailable }
        let data = try await client.profileIconData(path)
        guard self.client === client else { throw CancellationError() }
        return data
    }

    func saveCurrentProfile(_ patch: ProfilePreferencesPatch) async throws -> Profile {
        try await updateCurrentProfile { client, id in try await client.updateProfile(id, patch: patch) }
    }

    func saveCurrentProfilePIN(_ pin: String?) async throws -> Profile {
        try await updateCurrentProfile(allowsPINChange: true) { client, id in
            try await client.updateProfilePIN(id, pin: pin)
        }
    }

    func saveCurrentProfileIcon(_ data: Data) async throws -> Profile {
        try await updateCurrentProfile { client, id in try await client.uploadProfileIcon(id, data: data) }
    }

    private func updateCurrentProfile(allowsPINChange: Bool = false,
                                      _ update: (ServerClient, Int64) async throws -> Profile) async throws -> Profile {
        guard !isBusy, stage == .guide, let client, let profile else { throw ViewerError.profileUnavailable }
        let generation = guideGeneration
        let updated = try await update(client, profile.id)
        guard stage == .guide, self.client === client, guideGeneration == generation,
              let current = self.profile, current.id == profile.id else { throw CancellationError() }
        guard updated.id == current.id, updated.guideAudienceTier == current.guideAudienceTier,
              allowsPINChange || updated.hasPin == current.hasPin else {
            leaveGuide()
            forgetProfile()
            stage = .profiles
            throw ViewerError.profileUnavailable
        }
        // An in-flight periodic refresh may still contain the pre-save preferences.
        invalidateRefresh()
        self.profile = updated
        profiles = profiles.map { $0.id == updated.id ? updated : $0 }
        playback.updatePreferences(updated)
        return updated
    }

    // Stop using the active viewer without discarding its saved pin or cookie.
    // Reconnecting runs the credentialless probe before any replacement decision.
    private func requireReconnect() {
        returnToServer()
        error = "Could not verify the server certificate. Reconnect and check the fingerprint with the server owner."
    }

    func returnToServer() {
        leaveGuide()
        client = nil
        profiles = []
        candidate = nil
        offeredTrust = nil
        isReplacingTrust = false
        error = nil
        stage = .server
    }

    private func leaveAccount() {
        leaveGuide()
        profiles = []
        forgetProfile()
        stage = client == nil ? .server : .signIn
    }

    // A relaunch from the picker or PIN prompt must not restore the
    // previous viewer. Keep the account and approved server intact.
    private func forgetProfile() {
        if let client, var saved = savedServer(for: client.address) {
            saved.lastProfile = nil
            remember(saved, for: client.address)
        }
    }

    func signOut() async {
        guard !isBusy else { return }
        guard let client else {
            returnToServer()
            return
        }
        leaveAccount()
        await perform { try await client.signOut() }
    }

    private func restore(_ api: ServerClient, saved: RememberedServer?) async throws -> Bool {
        guard try await api.hasSession() else { return false }
        let status = try await api.authStatus()
        guard status.authenticated else { return false }
        serverName = saved?.name ?? api.address.host
        try await openProfiles(api, status: status)
        if let profile = profiles.first(where: { $0.id == saved?.lastProfile && !$0.hasPin }) {
            try await showGuide(api, profile: profile)
        }
        return true
    }

    private func prepareSignIn(_ api: ServerClient, name: String, enabled: Bool, saved: RememberedServer?) throws {
        guard enabled else { throw ServerConnectionError.pairingUnavailable }
        client = api
        serverName = name
        var remembered = saved ?? RememberedServer(name: name)
        remembered.name = name
        remembered.lastProfile = nil
        remember(remembered, for: api.address)
        stage = .signIn
    }

    private func openProfiles(_ api: ServerClient, status: AuthStatus) async throws {
        guard status.authenticated else { throw ServerConnectionError.sessionUnavailable }
        if status.mustChangePassword == true {
            try await api.signOut()
            throw ViewerError.passwordChangeRequired
        }
        client = api
        do {
            profiles = try await api.profiles()
        } catch {
            profiles = []
            stage = .profiles
            throw error
        }
        stage = .profiles
    }

    private func showGuide(_ api: ServerClient, profile: Profile) async throws {
        let guide = try await api.guide(for: profile)
        self.profile = profile
        self.isPaused = false
        self.channels = guide
        self.lockedProfile = nil
        playback.loadQualityPreferences(origin: api.origin)
        self.stage = .guide
        var saved = savedServer(for: api.address) ?? RememberedServer(name: serverName)
        saved.lastProfile = profile.id
        remember(saved, for: api.address)
        // The server records successful tunes per profile. Resolve that ID
        // against today's filtered lineup, never a saved row position.
        if let startingChannel = guide.playableChannel(from: profile.lastWatchedChannelId, step: 0, at: Date()) {
            watch(startingChannel, fullscreen: false)
        }
    }

    private func perform(_ action: () async throws -> Void) async {
        guard !isBusy else { return }
        isBusy = true
        error = nil
        defer { isBusy = false }
        do {
            try await action()
        } catch is CancellationError {
            return
        } catch let failure as ServerError where failure.isSessionExpired {
            sessionExpired()
        } catch where ServerConnectionError.isCertificateFailure(error) && (stage == .profiles || stage == .signIn) {
            if !Task.isCancelled { requireReconnect() }
        } catch {
            if !Task.isCancelled { self.error = Self.message(for: error) }
        }
    }

    private func sessionExpired() {
        leaveAccount()
        error = "Your session expired. Sign in again."
    }

    private static func message(for error: Error) -> String {
        if ServerConnectionError.isCertificateFailure(error) { return ServerConnectionError.invalidCertificate.localizedDescription }
        if let error = error as? URLError {
            switch error.code {
            case .timedOut: return "The server took too long to respond."
            case .cannotFindHost, .dnsLookupFailed: return "The server’s hostname could not be found."
            default: return "Unable to reach the server. Check the address and your connection."
            }
        }
        return error.localizedDescription
    }

    private func savedServer(for address: ServerAddress) -> RememberedServer? {
        #if targetEnvironment(simulator)
        if synthetic { return fixtureServer }
        #endif
        guard let data = defaults.data(forKey: Key.servers),
              let records = try? JSONDecoder().decode([String: RememberedServer].self, from: data) else { return nil }
        return records[address.origin.absoluteString]
    }

    private func remember(_ server: RememberedServer, for address: ServerAddress) {
        #if targetEnvironment(simulator)
        if synthetic {
            fixtureServer = server
            return
        }
        #endif
        var records = defaults.data(forKey: Key.servers).flatMap {
            try? JSONDecoder().decode([String: RememberedServer].self, from: $0)
        } ?? [:]
        records[address.origin.absoluteString] = server
        defaults.set(try? JSONEncoder().encode(records), forKey: Key.servers)
        defaults.set(address.origin.absoluteString, forKey: Key.recentServer)
        addressInput = address.origin.absoluteString
    }

    private enum Key {
        static let servers = "trustedServers"
        static let recentServer = "recentServer"
    }
}

private struct RememberedServer: Codable {
    var name: String
    var certificate: String?
    var fingerprint: String?
    var lastProfile: Int64?
}

private enum ViewerError: LocalizedError {
    case profileUnavailable, profileManagementUnavailable, invalidPIN, passwordChangeRequired

    var errorDescription: String? {
        switch self {
        case .profileUnavailable: "This profile is no longer available."
        case .profileManagementUnavailable: "Choose an admin profile to manage profiles."
        case .invalidPIN: "Profile PIN was not accepted."
        case .passwordChangeRequired: "Change your password in the server’s web interface before signing in."
        }
    }
}
