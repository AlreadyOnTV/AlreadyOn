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
    @State private var returningFromOptions = false
    private enum Control { case playPause, options, back, reveal }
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
            .defaultFocus($focused, showingControls ? (returningFromOptions ? .options : .playPause) : .reveal)
            .onExitCommand {
                guard !options else { return }
                if showingControls && canHideControls { hideControls() }
                else { closePlayer() }
            }
            .onPlayPauseCommand {
                if !options { togglePause() }
            }
            .onChange(of: playback.state) { _, state in
                // Play may have been disabled while the replacement stream started.
                if state == .playing && tvControlsVisible && !options && !returningFromOptions {
                    focused = .playPause
                }
                if case .failed = state {
                    returningFromOptions = false
                    options = false
                }
            }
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
        #if os(tvOS)
        returningFromOptions = false
        #endif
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
                // A plain tvOS button can acquire a glass focus plate even with
                // a clear label. Keep the remote target small and unpainted.
                Button(action: togglePause) {
                    Color.clear.frame(width: 64, height: 64).contentShape(Rectangle())
                }
                .buttonStyle(TVRemoteButtonStyle(highlighted: false))
                .focusEffectDisabled()
                .accessibilityLabel("Pause")
                .accessibilityHint("Press Left or Right to show controls")
                .accessibilityIdentifier("showPlayerControls")
                .focused($focused, equals: .reveal)
                .onMoveCommand { moveRemote($0, from: .reveal) }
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
            if options {
                PlayerOptions(playback: playback) {
                    returningFromOptions = true
                    options = false
                    renewControlsTimeout()
                }
                .accessibilityAddTraits(.isModal)
                .padding(.trailing, 32)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .onChange(of: showingControls) { _, visible in
            returningFromOptions = false
            // Wait until the newly visible remote target has joined the focus system.
            Task { @MainActor in
                await Task.yield()
                guard showingControls == visible, model.resumeState == .ready else { return }
                if case .failed = playback.state { return }
                focused = visible ? .playPause : .reveal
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
    // Mount only one set of remote targets at a time. A disabled strip
    // behind the menu can leave tvOS without a target on dismissal.
    private var tvControlsVisible: Bool { showingControls && !options && model.resumeState != .offline }

    // Route each press from its originating button. The focus engine can
    // already be updating FocusState by the time a move handler runs.
    private func moveRemote(_ direction: MoveCommandDirection, from source: Control) {
        guard !options, model.resumeState == .ready else { return }
        returningFromOptions = false
        revealControls()
        switch direction {
        case .up, .down:
            model.stepChannel(direction == .up ? -1 : 1)
        case .left where source == .back:
            focused = model.isPaused ? .playPause : .options
        case .left where source == .options:
            if playback.state == .playing { focused = .playPause }
        case .right where source == .playPause:
            focused = model.isPaused ? .back : .options
        case .right where source == .options:
            focused = .back
        default: break
        }
    }

    private var tvControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            playbackDetails
            HStack(spacing: 12) {
                playPause
                if let channel = model.selectedChannel {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        if let airing = channel.currentAiring(at: context.date) {
                            LiveProgramTime(airing: airing, now: context.date)
                                .font(.system(size: 21).monospacedDigit())
                        }
                    }
                }
                Spacer(minLength: 0)
                settings
                closeButton
            }
            .focusEffectDisabled()
            .task {
                // Restore the invoking button once it is back in the hierarchy.
                await Task.yield()
                guard !Task.isCancelled, returningFromOptions, model.resumeState == .ready else { return }
                if case .failed = playback.state { return }
                focused = .options
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 32)
        .padding(.bottom, 8)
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
            #if os(tvOS)
            .frame(height: 360)
            #else
            .frame(height: 220)
            #endif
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
        #if os(tvOS)
        Button(action: closePlayer) { Image(systemName: "viewfinder") }
            .accessibilityLabel("Exit fullscreen")
            .accessibilityIdentifier("closePlayer")
            .buttonStyle(TVRemoteButtonStyle(highlighted: focused == .back))
            .focused($focused, equals: .back)
            .onMoveCommand { moveRemote($0, from: .back) }
        #else
        Button(action: closePlayer) { Image(systemName: "arrow.down.right.and.arrow.up.left") }
            .accessibilityLabel("Return to guide")
            .accessibilityIdentifier("closePlayer")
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
    }
    #endif

    private var playPause: some View {
        Button(action: togglePause) {
            Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
        }
        .disabled(model.resumeState != .ready || (!model.isPaused && playback.state != .playing))
        .accessibilityLabel(model.isPaused ? "Rejoin live" : "Pause")
        .accessibilityIdentifier(isInlinePreview ? "previewPlayPause" : "playPause")
        #if os(tvOS)
        .buttonStyle(TVRemoteButtonStyle(highlighted: focused == .playPause))
        .focused($focused, equals: .playPause)
        .onMoveCommand { moveRemote($0, from: .playPause) }
        #endif
    }

    #if os(iOS)
    private var mute: some View {
        Button {
            renewControlsTimeout()
            model.toggleMute()
        } label: {
            Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        }
        .accessibilityLabel(model.isMuted ? "Unmute" : "Mute")
        .accessibilityIdentifier(isInlinePreview ? "previewToggleMute" : "toggleMute")
    }
    #endif

    private var settings: some View {
        Button {
            renewControlsTimeout()
            options = true
        } label: {
            #if os(tvOS)
            VStack(spacing: 4) {
                ForEach(0..<3) { _ in Circle().frame(width: 7, height: 7) }
            }
            #else
            Image(systemName: "ellipsis")
            #endif
        }
        .disabled(model.isPaused || model.resumeState != .ready)
        .accessibilityLabel("Playback options")
        .accessibilityIdentifier(isInlinePreview ? "previewPlaybackOptions" : "playbackOptions")
        #if os(tvOS)
        .buttonStyle(TVRemoteButtonStyle(highlighted: focused == .options))
        .focused($focused, equals: .options)
        .onMoveCommand { moveRemote($0, from: .options) }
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
                    #if os(iOS)
                    LiveProgramTime(airing: airing, now: context.date)
                        .font(.caption.monospacedDigit())
                    #endif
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
}

// Keep the clock next to the transport on TV and below the progress bar on phone.
private struct LiveProgramTime: View {
    let airing: GuideAiring
    let now: Date

    var body: some View {
        let duration = airing.endsAt.timeIntervalSince(airing.startsAt)
        let elapsed = min(duration, max(0, now.timeIntervalSince(airing.startsAt)))
        Text("\(timeLabel(elapsed)) / \(timeLabel(duration))")
            .accessibilityIdentifier("liveProgramTime")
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

#if os(tvOS)
// A fixed target keeps focus geometry independent of the symbol and avoids
// native button chrome when the controls disappear.
private struct TVRemoteButtonStyle: ButtonStyle {
    let highlighted: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 32, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 80, height: 80)
            .contentShape(Rectangle())
            .overlay {
                if highlighted { Rectangle().strokeBorder(.white, lineWidth: 3) }
            }
            .opacity(enabled && !configuration.isPressed ? 1 : 0.5)
    }
}
#else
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
    #if os(tvOS)
    let dismiss: () -> Void
    private enum Item: Hashable {
        case heading(Page), quality(Int), audio(Int?), subtitle(Int?)
    }
    @FocusState private var focus: Item?
    @State private var lastPage: Page = .quality
    #else
    @Environment(\.dismiss) private var dismiss
    #endif
    @State private var page: Page?
    private enum Page: Hashable { case quality, audio, subtitles }

    private var audioHeading: String {
        let track = playback.audioTracks.first { $0.id == playback.selectedAudio }
        return track.map { "Audio Tracks (\($0.label))" } ?? "Audio Tracks"
    }

    private var subtitleHeading: String {
        let track = playback.subtitleTracks.first { $0.id == playback.selectedSubtitle }
        return "Subtitles (\(track?.label ?? "Off"))"
    }

    private func trackLabel(_ title: String, selected: Bool) -> some View {
        HStack {
            Text(title)
            Spacer()
            if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
        }
        #if os(tvOS)
        .lineLimit(1)
        .frame(minHeight: 58)
        .padding(.horizontal, 18)
        #else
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
            .focused($focus, equals: .quality(height))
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
        #if os(tvOS)
        .focused($focus, equals: .audio(nil))
        #endif
        ForEach(playback.audioTracks, id: \.id) { track in
            Button {
                playback.selectAudio(index: track.id)
                dismiss()
            } label: {
                trackLabel(track.label, selected: playback.selectedAudio == track.id)
            }
            .accessibilityIdentifier("audio-\(track.id)")
            #if os(tvOS)
            .focused($focus, equals: .audio(track.id))
            #endif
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
        #if os(tvOS)
        .focused($focus, equals: .subtitle(nil))
        #endif
        .accessibilityAddTraits(playback.selectedSubtitle == nil ? .isSelected : [])
        ForEach(playback.subtitleTracks, id: \.id) { track in
            Button {
                playback.selectSubtitle(index: track.id)
                dismiss()
            } label: {
                trackLabel(track.label, selected: playback.selectedSubtitle == track.id)
            }
            .accessibilityIdentifier("subtitle-\(track.id)")
            #if os(tvOS)
            .focused($focus, equals: .subtitle(track.id))
            #endif
            .accessibilityAddTraits(playback.selectedSubtitle == track.id ? .isSelected : [])
        }
    }

    var body: some View {
        #if os(tvOS)
        // The overlay owns focus while open. Back first returns to its
        // category, then restores the options button in the transport strip.
        ViewThatFits(in: .vertical) {
            menu
            ScrollView { menu }
        }
        .buttonStyle(TVMenuButtonStyle())
        .focusEffectDisabled()
        .frame(width: 540)
        .frame(maxHeight: 420, alignment: .bottom)
        .onExitCommand {
            if page == nil { dismiss() } else { page = nil }
        }
        .task(id: page) {
            await Task.yield()
            guard !Task.isCancelled else { return }
            switch page {
            case .quality: focus = .quality(playback.maxHeight)
            case .audio: focus = .audio(playback.selectedAudio)
            case .subtitles: focus = .subtitle(playback.selectedSubtitle)
            case nil: focus = .heading(lastPage)
            }
        }
        #else
        ViewThatFits(in: .vertical) {
            menu
            ScrollView { menu }
        }
        .buttonStyle(.plain)
        .frame(width: 240)
        .frame(maxHeight: 230)
        #endif
    }

    private func heading(_ title: String, page destination: Page, id: String) -> some View {
        Button {
            #if os(tvOS)
            lastPage = destination
            #endif
            page = destination
        } label: {
            trackLabel(title, selected: false)
        }
        .accessibilityIdentifier(id)
        #if os(tvOS)
        .focused($focus, equals: .heading(destination))
        #endif
    }

    private var menu: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let page {
                #if os(iOS)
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
                #else
                Text(page == .quality ? "Quality" : page == .audio ? "Audio Tracks" : "Subtitles")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .accessibilityAddTraits(.isHeader)
                #endif
                switch page {
                case .quality: quality
                case .audio: audio
                case .subtitles: subtitles
                }
            } else {
                heading(playback.qualityHeading, page: .quality, id: "playbackQualityHeading")
                heading(audioHeading, page: .audio, id: "playbackAudioHeading")
                heading(subtitleHeading, page: .subtitles, id: "playbackSubtitleHeading")
            }
        }
        .padding(12)
        #if os(tvOS)
        .background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 8))
        #endif
    }
}

#if os(tvOS)
private struct TVMenuButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var focused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 25))
            .foregroundStyle(.white)
            .background(focused ? ViewerPalette.blue.opacity(0.65) : .clear)
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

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
