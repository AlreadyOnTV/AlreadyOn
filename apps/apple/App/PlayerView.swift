import AlreadyOnCore
import AVKit
import SwiftUI

// Fullscreen AVKit and the passive guide surface attach to the same live
// player, preserving the airing position when the viewer returns to the guide.
struct PlayerView: View {
    @ObservedObject var model: ViewerModel
    @ObservedObject var playback: PlaybackController
    @State private var options = false
    #if os(tvOS)
    @FocusState private var focused: Control?
    private enum Control { case back, previous, next, playPause, mute, options }
    #endif

    var body: some View {
        VStack(spacing: 0) {
            controls
                .padding(.horizontal, Self.inset)
                .padding(.vertical, 10)
                .background(ViewerPalette.background)
            GeometryReader { geometry in
                ZStack {
                    FullscreenVideo(player: playback.player)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                    PlaybackFeedback(state: playback.state, paused: model.isPaused, retry: playback.retry)
                    VStack {
                        Spacer()
                        PlaybackCaption(text: playback.caption)
                            .padding(.bottom, 44)
                    }
                    .allowsHitTesting(false)
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .sheet(isPresented: $options) {
            PlayerOptions(playback: playback)
        }
        #if os(tvOS)
        .defaultFocus($focused, .back)
        .onExitCommand { model.showPlayer = false }
        .onPlayPauseCommand(perform: model.togglePause)
        #endif
    }

    private var controls: some View {
        HStack(spacing: Self.spacing) {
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
            Spacer(minLength: 0)
            Button { model.stepChannel(-1) } label: {
                Image(systemName: "chevron.up")
            }
            .accessibilityLabel("Previous channel")
            .accessibilityIdentifier("previousChannel")
            #if os(tvOS)
            .focused($focused, equals: .previous)
            #endif
            Button { model.stepChannel(1) } label: {
                Image(systemName: "chevron.down")
            }
            .accessibilityLabel("Next channel")
            .accessibilityIdentifier("nextChannel")
            #if os(tvOS)
            .focused($focused, equals: .next)
            #endif
            Button(action: model.togglePause) {
                Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
            }
            .disabled(!model.isPaused && playback.state != .playing)
            .accessibilityLabel(model.isPaused ? "Rejoin live" : "Pause")
            .accessibilityIdentifier("playPause")
            #if os(tvOS)
            .focused($focused, equals: .playPause)
            #endif
            Button(action: model.toggleMute) {
                Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            }
            .accessibilityLabel(model.isMuted ? "Unmute" : "Mute")
            .accessibilityIdentifier("toggleMute")
            #if os(tvOS)
            .focused($focused, equals: .mute)
            #endif
            Button { options = true } label: {
                Image(systemName: "gearshape")
            }
            .disabled(model.isPaused)
            .accessibilityLabel("Playback options")
            .accessibilityIdentifier("playbackOptions")
            #if os(tvOS)
            .focused($focused, equals: .options)
            #endif
        }
        .buttonStyle(.bordered)
    }

    private static var inset: CGFloat {
        #if os(tvOS)
        60
        #else
        12
        #endif
    }

    private static var spacing: CGFloat {
        #if os(tvOS)
        20
        #else
        7
        #endif
    }
}

struct PlaybackFeedback: View {
    let state: PlaybackState
    var paused = false
    let retry: () -> Void

    var body: some View {
        switch state {
        case .idle:
            if paused {
                Text("Paused")
                    .padding(14)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
            }
        case .playing:
            EmptyView()
        case .tuning, .recovering:
            ProgressView(state == .tuning ? "Tuning…" : "Reconnecting…")
                .padding(16)
                .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
                .allowsHitTesting(false)
        case let .failed(message):
            VStack(spacing: 10) {
                Text(message).font(.callout).multilineTextAlignment(.center)
                Button("Retry Playback", action: retry)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("retryPlayback")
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
                HStack {
                    Text(height == 0 ? "Auto" : "\(height)p")
                    Spacer()
                    if playback.maxHeight == height { Image(systemName: "checkmark") }
                }
            }
            .accessibilityIdentifier("quality-\(height)")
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
                    Text("Playback Options").font(.title)
                    Text("Quality").font(.headline)
                    quality
                    Text("Audio").font(.headline)
                    audio
                    Text("Subtitles").font(.headline)
                    subtitles
                    Button("Done") { dismiss() }
                }
                .buttonStyle(.bordered)
                .padding(50)
            }
            .defaultFocus($focusedQuality, 0)
            .onExitCommand { dismiss() }
            #else
            List {
                Section("Quality") { quality }
                Section("Audio") { audio }
                Section("Subtitles") { subtitles }
            }
            .navigationTitle("Playback Options")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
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
