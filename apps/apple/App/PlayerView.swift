import AlreadyOnCore
import AVKit
import SwiftUI

// Fullscreen AVKit and the passive guide surface attach to the same live
// player, preserving the airing position when the viewer returns to the guide.
struct PlayerView: View {
    @ObservedObject var model: ViewerModel
    @ObservedObject var playback: PlaybackController
    @State private var options = false
    @State private var showingControls = true
    #if os(tvOS)
    @FocusState private var focused: Control?
    private enum Control { case back, previous, next, playPause, mute, options, hide, reveal }
    #endif

    var body: some View {
        playerSurface
            .background(Color.black.ignoresSafeArea())
            .sheet(isPresented: $options, onDismiss: {
                #if os(tvOS)
                if model.resumeState == .ready { focused = .options }
                #endif
            }) {
                PlayerOptions(playback: playback)
            }
            #if os(tvOS)
            .defaultFocus($focused, .back)
            .onExitCommand { model.showPlayer = false }
            .onPlayPauseCommand(perform: model.togglePause)
            .onChange(of: model.resumeState) { _, state in
                if state != .ready {
                    options = false
                    showingControls = true
                }
            }
            .onChange(of: playback.state) { _, state in
                if case .failed = state { showingControls = true }
            }
            #else
            .statusBarHidden(!showingControls)
            .persistentSystemOverlays(showingControls ? .automatic : .hidden)
            .accessibilityAction(.escape) { model.showPlayer = false }
            .onChange(of: playback.state) { _, state in
                if case .failed = state { showingControls = true }
            }
            #endif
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
            // On foreground return tvOS can restore the old Close button
            // over Retry. Leave only Retry focusable until the check resumes.
            // The remote Back command still exits to the guide.
            if showingControls && model.resumeState != .offline {
                VStack {
                    HStack(spacing: 20) {
                        channelHeader
                        Spacer(minLength: 0)
                        previous
                        next
                        playPause
                        mute
                        settings
                        Button { showingControls = false } label: {
                            Image(systemName: "eye.slash")
                        }
                        .accessibilityLabel("Hide controls")
                        .accessibilityHint("Press Select to show controls again")
                        .accessibilityIdentifier("hidePlayerControls")
                        .focused($focused, equals: .hide)
                        .disabled(model.resumeState != .ready || playback.state != .playing)
                    }
                    .buttonStyle(.bordered)
                    .padding(.horizontal, 36)
                    .padding(.vertical, 24)
                    .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 24))
                    Spacer()
                }
            } else if !showingControls && model.resumeState == .ready {
                Button { showingControls = true } label: {
                    Color.clear.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show controls")
                .accessibilityIdentifier("showPlayerControls")
                .focused($focused, equals: .reveal)
            }
            ViewerFeedback(model: model, playback: playback)
            VStack {
                Spacer()
                PlaybackCaption(text: playback.caption)
            }
            .allowsHitTesting(false)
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
            FullscreenVideo(player: playback.player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            Button { showingControls.toggle() } label: {
                Color.clear.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showingControls ? "Hide controls" : "Show controls")
            .accessibilityIdentifier("togglePlayerControls")
            ViewerFeedback(model: model, playback: playback)
            VStack(spacing: 0) {
                if showingControls {
                    HStack(spacing: 8) {
                        channelHeader
                        Spacer(minLength: 0)
                        mute
                        settings
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.76))
                }
                Spacer(minLength: 0)
                PlaybackCaption(text: playback.caption)
                    .allowsHitTesting(false)
                if showingControls {
                    HStack(spacing: 20) {
                        previous
                        playPause
                        next
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.8), in: Capsule())
                    .padding(.bottom, 8)
                }
            }
            .buttonStyle(PhonePlayerButtonStyle())
        }
        #endif
    }

    @ViewBuilder private var channelHeader: some View {
        Button { model.showPlayer = false } label: {
            Image(systemName: "chevron.backward")
        }
        .accessibilityLabel("Return to guide")
        .accessibilityIdentifier("closePlayer")
        #if os(tvOS)
        .focused($focused, equals: .back)
        #endif
        if let channel = model.selectedChannel {
            Text("\(channel.number)  \(channel.name)")
                .font(.headline)
                .lineLimit(1)
                .accessibilityIdentifier(playback.state == .playing ? "playbackReady" : "playingChannel")
        }
    }

    private var previous: some View {
        Button { model.stepChannel(-1) } label: {
            Image(systemName: "chevron.up")
        }
        .disabled(model.resumeState != .ready)
        .accessibilityLabel("Previous channel")
        .accessibilityIdentifier("previousChannel")
        #if os(tvOS)
        .focused($focused, equals: .previous)
        #endif
    }

    private var next: some View {
        Button { model.stepChannel(1) } label: {
            Image(systemName: "chevron.down")
        }
        .disabled(model.resumeState != .ready)
        .accessibilityLabel("Next channel")
        .accessibilityIdentifier("nextChannel")
        #if os(tvOS)
        .focused($focused, equals: .next)
        #endif
    }

    private var playPause: some View {
        Button(action: model.togglePause) {
            Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
        }
        .disabled(model.resumeState != .ready || (!model.isPaused && playback.state != .playing))
        .accessibilityLabel(model.isPaused ? "Rejoin live" : "Pause")
        .accessibilityIdentifier("playPause")
        #if os(tvOS)
        .focused($focused, equals: .playPause)
        #endif
    }

    private var mute: some View {
        Button(action: model.toggleMute) {
            Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        }
        .accessibilityLabel(model.isMuted ? "Unmute" : "Mute")
        .accessibilityIdentifier("toggleMute")
        #if os(tvOS)
        .focused($focused, equals: .mute)
        #endif
    }

    private var settings: some View {
        Button { options = true } label: {
            Image(systemName: "gearshape")
        }
        .disabled(model.isPaused || model.resumeState != .ready)
        .accessibilityLabel("Playback options")
        .accessibilityIdentifier("playbackOptions")
        #if os(tvOS)
        .focused($focused, equals: .options)
        #endif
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
            .frame(width: 48, height: 48)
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

private struct PlayerOptions: View {
    @ObservedObject var playback: PlaybackController
    @Environment(\.dismiss) private var dismiss

    private func trackLabel(_ title: String, selected: Bool) -> some View {
        HStack {
            Text(title)
            Spacer()
            if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
        }
    }

    @ViewBuilder private var quality: some View {
        ForEach(playback.qualityHeights, id: \.self) { height in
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
        Button("Profile Language") {
            playback.selectAudio(index: nil)
            dismiss()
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
        NavigationStack {
            #if os(tvOS)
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
            .defaultFocus($focusedQuality, 0)
            .task {
                await Task.yield()
                if !Task.isCancelled { focusedQuality = 0 }
            }
            .onExitCommand { dismiss() }
            #else
            List {
                Section {
                    quality
                } header: {
                    Text(playback.qualityHeading)
                        .textCase(nil)
                        .accessibilityIdentifier("playbackQualityHeading")
                }
                Section("Audio") { audio }
                Section("Subtitles") { subtitles }
            }
            .navigationTitle("Playback Options")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("playbackOptionsDone")
                }
            }
            #endif
        }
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
