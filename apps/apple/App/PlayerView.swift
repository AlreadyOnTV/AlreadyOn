import AlreadyOnCore
import AVKit
import SwiftUI

// Fullscreen and the passive guide surface attach to the same live player,
// preserving the airing position when the viewer returns to the guide.
struct PlayerView: View {
    @ObservedObject var model: ViewerModel
    @ObservedObject var playback: PlaybackController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var options = false
    @State private var showingControls = true
    @State private var controlsActivity = 0
    #if os(iOS)
    let inline: Bool
    let allowsAutomaticPictureInPicture: Bool
    @EnvironmentObject private var pictureInPicture: PhonePictureInPicture
    @State private var reachedLandscape = false

    init(model: ViewerModel, playback: PlaybackController, inline: Bool = false,
         allowsAutomaticPictureInPicture: Bool = true) {
        self.model = model
        self.playback = playback
        self.inline = inline
        self.allowsAutomaticPictureInPicture = allowsAutomaticPictureInPicture
        _showingControls = State(initialValue: !inline)
    }
    #endif
    #if os(tvOS)
    @FocusState private var focused: Control?
    private enum Control { case back, previous, next, playPause, mute, options, hide, reveal }
    #endif

    var body: some View {
        playerSurface
            .background(Color.black.ignoresSafeArea())
            .task(id: autoHideActivity) { [activity = autoHideActivity] in
                guard let activity else { return }
                // Tuning and options cancel this task. Start a full interval
                // once playback is ready and the controls can be dismissed.
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                guard !Task.isCancelled, autoHideActivity == activity else { return }
                hideControls()
            }
            .onChange(of: model.selectedChannelID) { previous, selected in
                guard isCurrentPlayer, previous != nil, selected != nil else { return }
                revealControls()
            }
            .onChange(of: model.resumeState) { _, state in
                guard isCurrentPlayer, state != .ready else { return }
                options = false
                revealControls()
            }
            .onChange(of: playback.state) { oldState, state in
                guard isCurrentPlayer else { return }
                // The initial inline tune starts collapsed. Later interruptions
                // expose controls as playback retunes or offers recovery.
                if case .failed = state {
                    revealControls()
                    #if os(iOS)
                    pictureInPicture.stop()
                    #endif
                } else if oldState == .playing && state != .playing {
                    revealControls()
                }
            }
            #if os(tvOS)
            .sheet(isPresented: $options, onDismiss: {
                if model.resumeState == .ready { focused = .options }
            }) {
                PlayerOptions(playback: playback)
            }
            .defaultFocus($focused, showingControls ? .back : .reveal)
            .onExitCommand { model.showPlayer = false }
            .onPlayPauseCommand(perform: togglePause)
            .onChange(of: focused) { _, control in
                if showingControls, control != nil, control != .reveal { renewControlsTimeout() }
            }
            #else
            .statusBarHidden(!inline && !showingControls)
            .persistentSystemOverlays(inline || showingControls ? .automatic : .hidden)
            .accessibilityAction(.escape) {
                if inline { hideControls() } else { closePlayer() }
            }
            .onAppear {
                if !inline { Self.requestOrientation(.landscape) }
            }
            .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { landscape in
                guard !inline else { return }
                if landscape {
                    reachedLandscape = true
                } else if reachedLandscape && !model.isPictureInPictureActive {
                    closePlayer()
                }
            }
            #endif
    }

    private var isCurrentPlayer: Bool {
        #if os(iOS)
        inline != model.showPlayer
        #else
        model.showPlayer
        #endif
    }

    private var canHideControls: Bool {
        isCurrentPlayer && model.resumeState == .ready && playback.state == .playing
            && !model.isPaused && !options
    }

    private var autoHideActivity: Int? {
        showingControls && canHideControls ? controlsActivity : nil
    }

    private func renewControlsTimeout() {
        controlsActivity &+= 1
    }

    private func revealControls() {
        renewControlsTimeout()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { showingControls = true }
    }

    private func hideControls() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { showingControls = false }
    }

    private func togglePause() {
        revealControls()
        model.togglePause()
    }

    private var playerSurface: some View {
        #if os(tvOS)
        // Keep the live item attached and edge-to-edge while the remote
        // switches between the control strip and unobstructed video.
        ZStack {
            FullscreenVideo(player: playback.player)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            if !showingControls && model.resumeState == .ready {
                Button(action: revealControls) {
                    Color.clear.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show controls")
                .accessibilityIdentifier("showPlayerControls")
                .focused($focused, equals: .reveal)
                // Once the row is gone, the remote still has a focused target
                // for both Select and directional navigation.
                .onMoveCommand { _ in revealControls() }
            }
            VStack(alignment: .leading, spacing: 0) {
                Spacer(minLength: 0)
                PlaybackCaption(text: playback.caption)
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
                // Leave only Retry focusable if the foreground check failed.
                if tvControlsVisible {
                    tvControls
                        .transition(.opacity)
                }
            }
            .background(alignment: .bottom) {
                if tvControlsVisible { controlsScrim.transition(.opacity) }
            }
            ViewerFeedback(model: model, playback: playback)
        }
        .onChange(of: showingControls) { _, visible in
            // Focus only when swapping controls. Dismissing the options
            // sheet must restore the gear instead of resetting this row.
            Task { @MainActor in
                await Task.yield()
                guard showingControls == visible, model.resumeState == .ready else { return }
                if case .failed = playback.state { return }
                focused = visible ? .back : .reveal
            }
        }
        #else
        // Only the video extends under the sensor housing and home indicator.
        // Keep the controller in one place across rotation and controls changes
        // so neither operation detaches the live item or acquires another lease.
        ZStack {
            if inline {
                phoneVideo
            } else {
                phoneVideo.ignoresSafeArea()
            }
            // The guide remains mounted under the fullscreen cover. Only the
            // visible player should expose captions and recovery actions.
            if isCurrentPlayer { phoneOverlay }
        }
        #endif
    }

    #if os(tvOS)
    private var tvControlsVisible: Bool { showingControls && model.resumeState != .offline }

    private var tvControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            playbackDetails
            HStack(spacing: 20) {
                closeButton
                Spacer(minLength: 0)
                previous
                next
                playPause
                mute
                settings
                Button(action: hideControls) {
                    Image(systemName: "eye.slash")
                }
                .accessibilityLabel("Hide controls")
                .accessibilityHint("Press Select to show controls again")
                .accessibilityIdentifier("hidePlayerControls")
                .focused($focused, equals: .hide)
                .disabled(!canHideControls)
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 40)
        .padding(.bottom, 24)
    }
    #else

    private var phoneOverlay: some View {
        ZStack {
            Button {
                if showingControls { hideControls() } else { revealControls() }
            } label: {
                Color.clear.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showingControls ? "Hide controls" : "Show controls")
            .accessibilityValue(inline && playback.state == .playing ? "Playing" : "")
            .accessibilityIdentifier(inline ? "togglePreviewControls" : "togglePlayerControls")
            ViewerFeedback(model: model, playback: playback)
            VStack(alignment: .leading, spacing: 0) {
                Spacer(minLength: 0)
                PlaybackCaption(text: playback.caption)
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
                if showingControls {
                    VStack(alignment: .leading, spacing: 0) {
                        playbackDetails
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: inline ? 0 : 2) {
                                phoneTransport
                                Spacer(minLength: 0)
                                phonePresentationControls
                            }
                            VStack(alignment: .trailing, spacing: 0) {
                                HStack(spacing: 0) { phoneTransport }
                                HStack(spacing: 0) { phonePresentationControls }
                            }
                        }
                        .buttonStyle(PhonePlayerButtonStyle())
                    }
                    .transition(.opacity)
                }
            }
            .padding(.horizontal, inline ? 5 : 12)
            .background(alignment: .bottom) {
                if showingControls { controlsScrim.transition(.opacity) }
            }
        }
    }

    private var phoneVideo: some View {
        PhoneVideoSurface(player: playback.player, pictureInPicture: pictureInPicture,
                          active: isCurrentPlayer,
                          playing: model.resumeState == .ready && playback.state == .playing && !model.isPaused,
                          allowsAutomatic: allowsAutomaticPictureInPicture)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var fullscreenButton: some View {
        Button {
            if let channel = model.selectedChannel { model.watch(channel) }
        } label: {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
        }
        .disabled(model.resumeState != .ready || model.selectedChannel?.currentAiring(at: .now) == nil)
        .accessibilityLabel("Fullscreen")
        .accessibilityIdentifier("openPlayer")
    }

    @ViewBuilder private var phoneTransport: some View {
        playPause
        previous
        next
    }

    @ViewBuilder private var phonePresentationControls: some View {
        mute
        settings
        if AVPictureInPictureController.isPictureInPictureSupported() {
            Button {
                renewControlsTimeout()
                pictureInPicture.start()
            } label: {
                Image(systemName: "pip.enter")
            }
            .accessibilityLabel("Picture in Picture")
            .accessibilityIdentifier(inline ? "previewPictureInPicture" : "pictureInPicture")
            .disabled(!pictureInPicture.canStart || model.isPictureInPictureActive
                      || playback.state != .playing || model.resumeState != .ready)
        }
        if inline { fullscreenButton } else { closeButton }
    }
    #endif

    private var controlsScrim: some View {
        LinearGradient(colors: [.clear, .black.opacity(0.9)], startPoint: .top, endPoint: .bottom)
            .frame(height: 220)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
    }

    @ViewBuilder private var playbackDetails: some View {
        if let channel = model.selectedChannel {
            LivePlaybackDetails(channel: channel, playing: playback.state == .playing,
                                compact: isInlinePreview)
                .allowsHitTesting(false)
        }
    }

    private var isInlinePreview: Bool {
        #if os(iOS)
        inline
        #else
        false
        #endif
    }

    private var closeButton: some View {
        Button(action: closePlayer) { Image(systemName: "arrow.down.right.and.arrow.up.left") }
        .accessibilityLabel("Return to guide")
        .accessibilityIdentifier("closePlayer")
        #if os(tvOS)
        .focused($focused, equals: .back)
        #endif
    }

    private func closePlayer() {
        #if os(iOS)
        Self.requestOrientation(.portrait)
        #endif
        model.showPlayer = false
    }

    #if os(iOS)
    static func requestOrientation(_ orientations: UIInterfaceOrientationMask) {
        // Use the foreground phone scene so rotation changes presentation only.
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: {
                ($0.activationState == .foregroundActive || $0.activationState == .foregroundInactive)
                    && $0.windows.contains(where: \.isKeyWindow)
            }) {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientations))
        }
    }
    #endif

    private var previous: some View {
        Button {
            renewControlsTimeout()
            model.stepChannel(-1, fullscreen: !isInlinePreview)
        } label: {
            Image(systemName: "chevron.up")
        }
        .disabled(model.resumeState != .ready)
        .accessibilityLabel("Previous channel")
        .accessibilityIdentifier(isInlinePreview ? "previewPreviousChannel" : "previousChannel")
        #if os(tvOS)
        .focused($focused, equals: .previous)
        #endif
    }

    private var next: some View {
        Button {
            renewControlsTimeout()
            model.stepChannel(1, fullscreen: !isInlinePreview)
        } label: {
            Image(systemName: "chevron.down")
        }
        .disabled(model.resumeState != .ready)
        .accessibilityLabel("Next channel")
        .accessibilityIdentifier(isInlinePreview ? "previewNextChannel" : "nextChannel")
        #if os(tvOS)
        .focused($focused, equals: .next)
        #endif
    }

    private var playPause: some View {
        Button(action: togglePause) {
            Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
        }
        .disabled(model.resumeState != .ready || (!model.isPaused && playback.state != .playing))
        .accessibilityLabel(model.isPaused ? "Rejoin live" : "Pause")
        .accessibilityIdentifier(isInlinePreview ? "previewPlayPause" : "playPause")
        #if os(tvOS)
        .focused($focused, equals: .playPause)
        #endif
    }

    private var mute: some View {
        Button {
            renewControlsTimeout()
            model.toggleMute()
        } label: {
            Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        }
        .accessibilityLabel(model.isMuted ? "Unmute" : "Mute")
        .accessibilityIdentifier(isInlinePreview ? "previewToggleMute" : "toggleMute")
        #if os(tvOS)
        .focused($focused, equals: .mute)
        #endif
    }

    private var settings: some View {
        Button {
            renewControlsTimeout()
            options = true
        } label: {
            Image(systemName: "ellipsis")
        }
        .disabled(model.isPaused || model.resumeState != .ready)
        .accessibilityLabel("Playback options")
        .accessibilityIdentifier(isInlinePreview ? "previewPlaybackOptions" : "playbackOptions")
        #if os(tvOS)
        .focused($focused, equals: .options)
        #else
        .popover(isPresented: $options, arrowEdge: .bottom) {
            PlayerOptions(playback: playback)
                .presentationCompactAdaptation(.popover)
        }
        #endif
    }
}

private struct LivePlaybackDetails: View {
    let channel: GuideChannel
    let playing: Bool
    let compact: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let airing = channel.currentAiring(at: context.date)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(channel.number.formatted(.number.grouping(.never))).font(compact ? .headline : .title2.bold())
                            .accessibilityLabel("\(channel.number)  \(channel.name)")
                            .accessibilityIdentifier(playing && !compact ? "playbackReady" : "playingChannel")
                        Text(channel.name).font(.caption).lineLimit(1).accessibilityHidden(true)
                    }
                    if let airing {
                        Rectangle()
                            .fill(.white.opacity(0.45))
                            .frame(width: 1, height: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(airing.displayTitle).font(.headline).lineLimit(1)
                                .accessibilityIdentifier(playing && compact ? "playbackReady" : "currentProgram")
                            if let episode = episodeLabel(airing) {
                                Text(episode).font(.subheadline).lineLimit(1)
                            }
                        }
                    }
                }
                if let airing {
                    let duration = airing.endsAt.timeIntervalSince(airing.startsAt)
                    let elapsed = min(duration, max(0, context.date.timeIntervalSince(airing.startsAt)))
                    ProgressView(value: elapsed, total: duration)
                        .tint(ViewerPalette.blue)
                        .accessibilityLabel("Live program progress")
                    Text("\(timeLabel(elapsed)) / \(timeLabel(duration))")
                        .font(.caption.monospacedDigit())
                        .accessibilityIdentifier("liveProgramTime")
                }
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func episodeLabel(_ airing: GuideAiring) -> String? {
        if let season = airing.seasonNumber, let episode = airing.episodeNumber, episode > 0 {
            let number = String(format: "S%02dE%02d", season, episode)
            return airing.title == airing.displayTitle ? number : "\(number) - \(airing.title)"
        }
        return airing.title == airing.displayTitle ? nil : airing.title
    }

    private func timeLabel(_ seconds: TimeInterval) -> String {
        let rounded = Int(seconds)
        let hours = rounded / 3600
        let minutes = rounded / 60 % 60
        let seconds = rounded % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

#if os(iOS)
// Keep each symbol's tap target independent of its natural glyph width.
private struct PhonePlayerButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 21, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .background(configuration.isPressed ? ViewerPalette.raised : .clear, in: Circle())
            .opacity(enabled ? 1 : 0.45)
    }
}
#endif

// A failed foreground check must retry the account and guide, never
// send the old playback selection directly to the tune endpoint.
struct ViewerFeedback: View {
    @ObservedObject var model: ViewerModel
    @ObservedObject var playback: PlaybackController
    var retryFocus: FocusState<Bool>.Binding? = nil

    var body: some View {
        switch model.resumeState {
        case .ready:
            PlaybackFeedback(state: playback.state, paused: model.isPaused, freeingCapacity: playback.freeingCapacity,
                             retry: playback.retry, retryFocus: retryFocus)
        case .checking:
            ProgressView("Refreshing guide…")
                .padding()
                .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
        case .offline:
            VStack(spacing: 8) {
                Text("Couldn’t refresh the guide.").font(.callout)
                    .accessibilityIdentifier("resumeError")
                Button("Try Again") { Task { await model.refreshGuide() } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("retryResume")
                    .accessibilityHint("Check your account and refresh the guide")
                    #if os(tvOS)
                    .modifier(RetryFocus(guideFocus: retryFocus))
                    #endif
            }
            .padding()
            .background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

#if os(tvOS)
// The same feedback appears over the guide preview and the fullscreen video.
// Give the remote a reachable recovery action even when the channel is disabled.
private struct RetryFocus: ViewModifier {
    let guideFocus: FocusState<Bool>.Binding?
    @FocusState private var playerFocused: Bool

    func body(content: Content) -> some View {
        let focus = guideFocus ?? $playerFocused
        return content
            .focused(focus)
            .task {
                await Task.yield()
                if !Task.isCancelled { focus.wrappedValue = true }
            }
    }
}
#endif

struct PlaybackFeedback: View {
    let state: PlaybackState
    var paused = false
    var freeingCapacity = false
    let retry: () -> Void
    var retryFocus: FocusState<Bool>.Binding? = nil

    var body: some View {
        switch state {
        case .idle:
            if paused {
                Text("Paused")
                    .accessibilityIdentifier("playbackPaused")
                    .padding(14)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
                    .allowsHitTesting(false)
            }
        case .playing:
            EmptyView()
        case .tuning, .recovering:
            ProgressView(state == .recovering ? "Reconnecting…" : freeingCapacity ? "Freeing up server capacity…" : "Tuning…")
                .padding(16)
                .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
                .allowsHitTesting(false)
        case let .failed(message):
            VStack(spacing: 10) {
                Text(message).font(.callout).multilineTextAlignment(.center)
                    .accessibilityIdentifier("playbackError")
                Button("Retry Playback", action: retry)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("retryPlayback")
                    .accessibilityHint("Request a new stream for this channel")
                    #if os(tvOS)
                    .modifier(RetryFocus(guideFocus: retryFocus))
                    #endif
            }
            .padding(16)
            .background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 12))
            .padding(16)
        }
    }
}

struct PlaybackCaption: View {
    let text: String

    var body: some View {
        if !text.isEmpty {
            Text(text)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.vertical, 5)
                .padding(.horizontal, 10)
                .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 5))
                .padding(.horizontal, 40)
                .padding(.bottom, 14)
                .accessibilityIdentifier("playbackCaption")
        }
    }
}

extension PlaybackController {
    var qualityMenuHeights: [Int] {
        // Menus show Auto first and highest caps first. Negotiation uses the ascending ladder.
        [0] + qualityHeights.filter { $0 > 0 }.sorted(by: >)
    }
}

private struct PlayerOptions: View {
    @ObservedObject var playback: PlaybackController
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @State private var page: Page?
    private enum Page { case quality, audio, subtitles }

    private var audioHeading: String {
        let track = playback.audioTracks.first { $0.id == playback.selectedAudio }
        return track.map { "Audio Tracks (\($0.label))" } ?? "Audio Tracks"
    }

    private var subtitleHeading: String {
        let track = playback.subtitleTracks.first { $0.id == playback.selectedSubtitle }
        return "Subtitles (\(track?.label ?? "Off"))"
    }
    #endif

    private func trackLabel(_ title: String, selected: Bool) -> some View {
        HStack {
            Text(title)
            Spacer()
            if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
        }
        #if os(iOS)
        .frame(minHeight: 42)
        .contentShape(Rectangle())
        #endif
    }

    @ViewBuilder private var quality: some View {
        ForEach(playback.qualityMenuHeights, id: \.self) { height in
            Button {
                playback.selectQuality(height)
                dismiss()
            } label: {
                trackLabel(height == 0 ? "Auto" : "\(height)p", selected: playback.maxHeight == height)
            }
            .accessibilityIdentifier("quality-\(height)")
            .accessibilityAddTraits(playback.maxHeight == height ? .isSelected : [])
            #if os(tvOS)
            .focused($focusedQuality, equals: height)
            #endif
        }
    }

    @ViewBuilder private var audio: some View {
        Button {
            playback.selectAudio(index: nil)
            dismiss()
        } label: {
            trackLabel("Profile Language", selected: false)
        }
        .accessibilityIdentifier("profileAudio")
        ForEach(playback.audioTracks, id: \.id) { track in
            Button {
                playback.selectAudio(index: track.id)
                dismiss()
            } label: {
                trackLabel(track.label, selected: playback.selectedAudio == track.id)
            }
            .accessibilityIdentifier("audio-\(track.id)")
            .accessibilityAddTraits(playback.selectedAudio == track.id ? .isSelected : [])
        }
    }

    @ViewBuilder private var subtitles: some View {
        Button {
            playback.selectSubtitle(index: nil)
            dismiss()
        } label: {
            trackLabel("Off", selected: playback.selectedSubtitle == nil)
        }
        .accessibilityIdentifier("subtitlesOff")
        .accessibilityAddTraits(playback.selectedSubtitle == nil ? .isSelected : [])
        ForEach(playback.subtitleTracks, id: \.id) { track in
            Button {
                playback.selectSubtitle(index: track.id)
                dismiss()
            } label: {
                trackLabel(track.label, selected: playback.selectedSubtitle == track.id)
            }
            .accessibilityIdentifier("subtitle-\(track.id)")
            .accessibilityAddTraits(playback.selectedSubtitle == track.id ? .isSelected : [])
        }
    }

    #if os(tvOS)
    @FocusState private var focusedQuality: Int?
    #endif

    var body: some View {
        #if os(tvOS)
        NavigationStack {
            // Keep focus on the actual button as rows scroll into view.
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("Playback Options").font(.title).accessibilityAddTraits(.isHeader)
                    Text(playback.qualityHeading).font(.headline).accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("playbackQualityHeading")
                    quality
                    Text("Audio").font(.headline).accessibilityAddTraits(.isHeader)
                    audio
                    Text("Subtitles").font(.headline).accessibilityAddTraits(.isHeader)
                    subtitles
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("playbackOptionsDone")
                }
                .buttonStyle(.bordered)
                .padding(50)
            }
            .defaultFocus($focusedQuality, playback.maxHeight)
            .task {
                await Task.yield()
                // Resume at the saved choice when reopening with the remote.
                if !Task.isCancelled { focusedQuality = playback.maxHeight }
            }
            .onExitCommand { dismiss() }
        }
        #else
        ViewThatFits(in: .vertical) {
            phoneMenu
            ScrollView { phoneMenu }
        }
        .buttonStyle(.plain)
        .frame(width: 240)
        .frame(maxHeight: 230)
        #endif
    }

    #if os(iOS)
    private var phoneMenu: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let page {
                Button {
                    self.page = nil
                } label: {
                    Label("Playback Options", systemImage: "chevron.left")
                        .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("playbackOptionsBack")
                .padding(.bottom, 10)
                Divider()
                switch page {
                case .quality: quality
                case .audio: audio
                case .subtitles: subtitles
                }
            } else {
                Button { page = .quality } label: { trackLabel(playback.qualityHeading, selected: false) }
                    .accessibilityIdentifier("playbackQualityHeading")
                Button { page = .audio } label: { trackLabel(audioHeading, selected: false) }
                    .accessibilityIdentifier("playbackAudioHeading")
                Button { page = .subtitles } label: { trackLabel(subtitleHeading, selected: false) }
                    .accessibilityIdentifier("playbackSubtitleHeading")
            }
        }
        .padding(12)
    }
    #endif
}

#if os(tvOS)
struct VideoSurface: UIViewRepresentable {
    let player: AVPlayer?

    func makeUIView(context: Context) -> PlayerSurface {
        let view = PlayerSurface()
        view.backgroundColor = .black
        view.layerPlayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: PlayerSurface, context: Context) { view.layerPlayer.player = player }

    final class PlayerSurface: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var layerPlayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

private struct FullscreenVideo: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.videoGravity = .resizeAspect
        // Use the live-channel controls above so pause always rejoins
        // the current schedule when playback resumes.
        controller.showsPlaybackControls = false
        controller.requiresLinearPlayback = true
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }
}
#endif
